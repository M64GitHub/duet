//! Help popup — a rounded-border overlay (neovim-float style) over the
//! current screen, toggled by the help key ('?'). MULTIPAGE (m64's
//! spec): a GLOBAL page (transport, screens, files — true everywhere)
//! plus one sparse page per view; ◀ ▶ browse them viz-selector style,
//! and opening help JUMPS to the current view's page. Renders the
//! LIVE keymap, so a reconfigured layout documents itself.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const kb = @import("keymap.zig");
const widgets = @import("widgets.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

/// How wide the popup wants to be. It was 70 for six sessions and the
/// right-hand column had been paying for it in abbreviations — the
/// descriptions have `bw - 47` columns before the scrollbar draws over
/// them, so at 70 that was 21 and "note off/cut/fade/clear" lost its
/// last letter. 78 gives the same column 29 and stops the packing.
/// It is a WANT, not a floor: `draw` still takes `c.w -| 4`, so an
/// 80-column terminal simply gets 76 (GOTCHAS — pin PTY_COLS before
/// claiming which presentation you tested).
pub const BODY_W: usize = 78;

pub const N_PAGES: u8 = 8;
const NAMES = [N_PAGES][]const u8{
    "GLOBAL", "PROJ", "SONG", "PATTERN", "BLOCK", "INS", "MIXER", "VIZ",
};

/// The help page a view jumps to when '?' opens (GLOBAL is one ◀ away).
///
/// XII gave the pattern page a SECOND destination: with a block marked,
/// '?' lands on BLOCK instead. The mark's vocabulary is a page's worth
/// of keys on its own, and the jump is what makes it findable without
/// already knowing it is there — the same trick that put you on
/// PATTERN in the first place.
pub fn pageIndexFor(p: hud.Page) u8 {
    return switch (p) {
        .project => 1,
        .song, .song_swm => 2,
        .pattern => 3,
        .instruments => 5,
        .mixer, .mixer_fx => 6,
        .visualizer => 7,
    };
}

/// ... and the same question with the block state folded in.
pub fn pageIndexForState(st: *const hud.State) u8 {
    if (st.page() == .pattern and st.sel.on) return 4;
    return pageIndexFor(st.page());
}

/// A CLIPPED, MEASURING WINDOW onto the popup's body — and the reason a
/// help page can no longer run off the bottom edge.
///
/// The old rule was "a page has an 18-row budget and nothing enforces
/// it" (GOTCHAS): a column that overran drew straight through the
/// border onto the screen behind. Pages now write through this, with
/// exactly the arithmetic they always had — rows numbered from 0 — and
/// it does two things they never have to know about: it SKIPS anything
/// outside the visible band, and it records how far the page actually
/// reached, so `draw` can size the scrollbar and clamp the scroll.
///
/// One page function therefore serves both passes: a probe (`bot ==
/// top`, so nothing is drawn) measures, then the real one draws.
const Pane = struct {
    c: *TextCanvas,
    top: usize = 0, // first drawable canvas row (inclusive)
    bot: usize = 0, // one past the last (exclusive)
    dy: isize = 0, // logical row -> canvas row (this is the scroll)
    reach: usize = 0, // how many logical rows the page used
    /// Where the RIGHT column starts, so the left one cannot write into
    /// it (0 = this page is one column and owns the whole width).
    split: usize = 0,
    /// One past the last writable column — the scrollbar's own seat.
    /// 0 = unmeasured, and then nothing is bounded.
    edge: usize = 0,
    /// Did anything have to be cut? A page that overruns is a BUG, not
    /// a presentation: the test below asserts this stays false at the
    /// smallest terminal, so the clipping is a net, never a layout.
    overrun: bool = false,
    /// Show every instrument kind on the INS page, not only the selected
    /// list's: the documentation's reading of it (`dumpPages`).
    every: bool = false,

    /// The canvas row for a logical one, or null when it is off-window.
    fn at(self: *Pane, y: usize) ?usize {
        if (y + 1 > self.reach) self.reach = y + 1;
        const cy = @as(isize, @intCast(y)) + self.dy;
        if (cy < @as(isize, @intCast(self.top)) or cy >= @as(isize, @intCast(self.bot)))
            return null;
        return @intCast(cy);
    }

    /// How many columns are left for something starting at `x` — the
    /// column boundary in the two-column pages, the scrollbar's seat
    /// in every page.
    fn room(self: *const Pane, x: usize) usize {
        if (self.edge == 0) return std.math.maxInt(usize);
        const stop = if (self.split != 0 and x < self.split) self.split - 1 else self.edge;
        return stop -| x;
    }

    fn str(self: *Pane, x: usize, y: usize, s: []const u8, fg: theme.Rgb, bg: theme.Rgb) void {
        var n = @min(s.len, self.room(x));
        if (n < s.len) {
            self.overrun = true;
            // putStr is byte-wise: never cut a codepoint in half
            while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
        }
        if (self.at(y)) |cy| self.c.putStr(x, cy, s[0..n], fg, bg);
    }

    fn put(self: *Pane, x: usize, y: usize, ch: u21, fg: theme.Rgb, bg: theme.Rgb) void {
        if (self.room(x) == 0) {
            self.overrun = true;
            return;
        }
        if (self.at(y)) |cy| self.c.put(x, cy, ch, fg, bg);
    }

    fn fill(self: *Pane, x: usize, y: usize, n: usize, ch: u21, fg: theme.Rgb, bg: theme.Rgb) void {
        const w = @min(n, self.room(x));
        if (w < n) self.overrun = true;
        if (self.at(y)) |cy| self.c.putRepeat(x, cy, w, ch, fg, bg);
    }
};

/// How far a page can be scrolled — 0 means it fits and UP/DOWN do
/// nothing. main.zig asks so the keys and the drawing agree (the
/// partial-context bug from earlier this session: never compute the
/// same thing twice).
pub fn maxScroll(c: *const TextCanvas, st: *const hud.State, km: *const kb.Keymap) usize {
    const bh: usize = @min(c.h -| 2, 22);
    if (bh < 12) return 0;
    var probe = Pane{ .c = @constCast(c) };
    drawBody(&probe, st, km, @min(st.help_page, N_PAGES - 1), @min(c.w -| 4, BODY_W), 0);
    return probe.reach -| bodyHeight(bh);
}

fn bodyHeight(bh: usize) usize {
    return bh -| 4; // top edge, the page strip, a gap, the bottom edge
}

pub fn draw(c: *TextCanvas, st: *const hud.State, km: *const kb.Keymap) void {
    const bw: usize = @min(c.w -| 4, BODY_W);
    const bh: usize = @min(c.h -| 2, 22);
    if (bw < 40 or bh < 12) return; // terminal too small for the popup
    const x0 = (c.w - bw) / 2;
    const y0 = (c.h - bh) / 2;

    var buf: [80]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, " KEYS: {s} ", .{km.name()}) catch " KEYS ";
    widgets.frame(c, x0, y0, bw, bh, title);
    const close_lab = std.fmt.bufPrint(&buf, " {s} or ESC closes ", .{km.label(.help)}) catch "";
    if (close_lab.len + 4 < bw)
        c.putStr(x0 + bw - close_lab.len - 3, y0 + bh - 1, close_lab, theme.text_dim, theme.header_bg);

    // ---- the page selector strip (the viz idiom)
    const page = @min(st.help_page, N_PAGES - 1);
    var strip_w: usize = 4; // arrows + margins
    for (NAMES) |n| strip_w += n.len;
    strip_w += (N_PAGES - 1) * 3; // " · "
    var x = x0 + (bw -| strip_w) / 2;
    const sy = y0 + 1;
    c.put(x, sy, 0x25C0, theme.accent, theme.bg); // ◀
    x += 2;
    for (NAMES, 0..) |n, i| {
        if (i > 0) {
            c.put(x + 1, sy, 0xB7, theme.dots, theme.bg); // ·
            x += 3;
        }
        const cur = i == page;
        if (cur) c.putRepeat(x -| 1, sy, n.len + 2, ' ', theme.focus_fg, theme.header_bg);
        c.putStr(x, sy, n, if (cur) theme.text_bright else theme.text_dim, if (cur) theme.header_bg else theme.bg);
        x += n.len;
    }
    c.put(x + 1, sy, 0x25B6, theme.accent, theme.bg); // ▶

    // ---- page content, in two passes: measure, clamp, then draw
    const body_top = y0 + 3;
    const body_h = bodyHeight(bh);
    var probe = Pane{ .c = c };
    drawBody(&probe, st, km, page, bw, x0);
    const content = probe.reach;
    const max_scroll = content -| body_h;
    const scroll = @min(st.help_scroll, max_scroll);

    var pane = Pane{
        .c = c,
        .top = body_top,
        .bot = body_top + body_h,
        .dy = @as(isize, @intCast(body_top)) - @as(isize, @intCast(scroll)),
    };
    drawBody(&pane, st, km, page, bw, x0);

    // the page is taller than the window: say so, and say which way
    if (max_scroll > 0) {
        widgets.scrollbar(c, x0 + bw - 2, body_top, body_h, content, body_h, scroll);
        c.putStr(x0 + 3, y0 + bh - 1, " LT/RT page  UP/DN scroll ", theme.text_dim, theme.header_bg);
    } else {
        c.putStr(x0 + 3, y0 + bh - 1, " LT/RT page ", theme.text_dim, theme.header_bg);
    }
}

/// Every page, as plain text, unclipped — the `--dump-help` road.
/// The popup's own drawers run at their own width (`BODY_W`) into a
/// canvas tall enough that nothing scrolls, and the text layer is
/// dumped page by page under a `## NAME` line: what `docs/keys.md`
/// is generated from, so the key reference is the popup's own words
/// rendered off the keymap it is asked about.
pub fn dumpPages(allocator: std.mem.Allocator, st: *const hud.State, km: *const kb.Keymap) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(allocator);
    const H: usize = 80;
    var c = try TextCanvas.init(allocator, BODY_W, H);
    defer c.deinit();
    for (0..N_PAGES) |i| {
        const page: u8 = @intCast(i);
        c.clear();
        var pane = Pane{ .c = &c, .top = 0, .bot = H, .dy = 0, .every = true };
        drawBody(&pane, st, km, page, BODY_W, 0);
        std.debug.assert(!pane.overrun and pane.reach <= H);
        const text = try c.dumpAlloc(allocator);
        defer allocator.free(text);
        try out.writer(allocator).print("## {s}\n", .{NAMES[i]});
        var rows = std.mem.splitScalar(u8, text, '\n');
        var n: usize = 0;
        while (rows.next()) |row| : (n += 1) {
            if (n >= pane.reach) break;
            const trimmed = std.mem.trimRight(u8, row, " ");
            try out.appendSlice(allocator, trimmed);
            try out.append(allocator, '\n');
        }
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

/// The page bodies, numbered from row 0 — the Pane owns where row 0
/// lands on the canvas and whether it lands at all.
fn drawBody(
    p: *Pane,
    st: *const hud.State,
    km: *const kb.Keymap,
    page: u8,
    bw: usize,
    x0: usize,
) void {
    const lx = x0 + 3;
    const rx = x0 + 38;
    const lw = 33;
    const rw = bw -| 41;
    // the page's own geometry, handed to the Pane so a line that
    // outgrows its column is CUT instead of written into the neighbour
    // (the s49 widening found one that had been doing exactly that).
    // The one-column pages own the full width and set no split.
    p.edge = x0 + bw - 2; // the scrollbar's seat
    p.split = switch (page) {
        // the MIXER page joined them in M32: the strips on the left,
        // the send FX on the right (the instruments page's own seam —
        // left is the thing, right is what you do to it)
        0, 2, 3, 4, 5, 6 => rx,
        else => 0,
    };
    switch (page) {
        0 => drawGlobal(p, st, km, lx, rx, lw, rw, 0),
        1 => drawProject(p, km, lx, lw, 0),
        2 => drawSong(p, lx, rx, 0),
        3 => drawPattern(p, km, lx, lw, rx, 0),
        4 => drawBlock(p, km, lx, rx, 0),
        // ... and the instruments page is the SELECTED LIST's (XXXIV.2)
        5 => drawInstruments(p, km, if (p.every) null else st.rackSec(), lx, lw, rx, rw, 0),
        // the mixer page is literal keys but for the ZONE JUMP, which is
        // a real bindable action and renders off the live keymap (IX.7)
        6 => drawVolfx(p, km, lx, lw, rx, 0),
        else => drawViz(p, lx, 0),
    }
}

fn sec(p: *Pane, x: usize, y: usize, t: []const u8) void {
    p.str(x, y, t, theme.chan_hdr, theme.bg);
}

/// A key column and its meaning. The value sits at +9 — unless the key
/// is that long itself, in which case it is PUSHED rather than allowed
/// to touch.
///
/// s62 found this trap three times in one session: `EXPAND +20` drew
/// `EXPAND +2show 20 more slots` (and had been for seven sessions),
/// `CLR+NOTES` ran straight into its own description, and a new
/// `NEW SWM..` line did it again while being written. Counting to nine
/// is not a thing an author should have to do; the column does it.
fn fixed(p: *Pane, x: usize, y: usize, keys: []const u8, what: []const u8) void {
    p.str(x, y, keys, theme.accent_hot, theme.bg);
    p.str(x + @max(@as(usize, 9), keys.len + 1), y, what, theme.text, theme.bg);
}

fn drawGlobal(
    p: *Pane,
    st: *const hud.State,
    km: *const kb.Keymap,
    lx: usize,
    rx: usize,
    lw: usize,
    rw: usize,
    top: usize,
) void {
    var y = top;
    sec(p, lx, y, "TRANSPORT");
    y += 1;
    for ([_]kb.Action{
        .play_start, .play_resume, .play_pattern, .stop, .rewind, .jam_all_off,
    }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    sec(p, lx, y, "FILES");
    y += 1;
    for ([_]kb.Action{
        .open_file,   .open_instrument, .project_save,
        .project_new, .export_audio,    .export_sample,
    }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    // VIII.5: the one popup nobody presses a key for — so the only
    // place it can be explained BEFORE it appears is here
    fixed(p, lx, y, "after ^S", "SAVE REPORT: patterns");
    p.str(lx + 9, y + 1, "nothing plays, kept", theme.text_dim, theme.bg);
    p.str(lx + 9, y + 2, "ENTER x2 = CLEAR ALL", theme.text_dim, theme.bg);
    y += 4;
    kv(p, lx, y, lw, km, .reload_keys);
    y += 1;
    kv(p, lx, y, lw, km, .quit);
    p.str(lx + 9, y + 1, "(and ESC: press twice)", theme.text_dim, theme.bg);

    // right column: the SCREEN LIST, drawn as the column it is — you
    // are looking at the same shape your fingers walk (session 20)
    y = top;
    sec(p, rx, y, "SCREENS");
    y += 1;
    kv(p, rx, y, rw, km, .screen_next);
    y += 1;
    kv(p, rx, y, rw, km, .screen_prev);
    y += 1;
    // s62: F2 is IT's pattern-editor key, and a jump belongs beside the
    // two flips it is NOT — s63 gave it the other three, so the F-row
    // reaches every screen the way Impulse Tracker's does
    for ([_]kb.Action{ .page_pattern, .page_rack, .page_song, .page_project }) |a| {
        kv(p, rx, y, rw, km, a);
        y += 1;
    }
    fixed(p, rx, y, "^UP/DN", "up and down this list");
    y += 2;
    drawScreenList(p, st, rx + 2, y);
    y += hud.SCREEN_ROWS.len + 1;
    // UNDO is on the GLOBAL page because it works everywhere — and the
    // header is the whole model: it acts on the target the cursor is
    // on, and never on anything you cannot see (session 23). The old
    // "SPACE = EDIT/JAM" note left with it: the PATTERN page documents
    // that key already, and this column had no room for both.
    sec(p, rx, y, "UNDO (the thing you are on)");
    y += 1;
    for ([_]kb.Action{ .undo, .redo, .undo_list }) |a| {
        kv(p, rx, y, rw, km, a);
        y += 1;
    }
    fixed(p, rx, y, "ENTER", "in ^U: travel to line");
    y += 1;
    y += 1;
    sec(p, rx, y, "IN THE FILE DIALOG");
    // putStr is byte-wise ASCII (GOTCHAS): the separator dot is a
    // CODEPOINT put, never a character in the string
    p.str(rx, y + 1, "SPACE play", theme.text_dim, theme.bg);
    p.put(rx + 11, y + 1, 0xB7, theme.dots, theme.bg); // ·
    p.str(rx + 13, y + 1, "S-UP/DN oct", theme.text_dim, theme.bg);
}

/// The screen list, one rung per line, the screen you are on inverted.
/// The work rung prints BOTH its halves with a bar between them, which
/// is the whole navigation model in one glyph: everything is a step up
/// or down, except those two, which are a TAB apart.
fn drawScreenList(p: *Pane, st: *const hud.State, x: usize, y0: usize) void {
    for (hud.SCREEN_ROWS, 0..) |rung, ry| {
        var cx = x;
        const pair = rung[0] != rung[1];
        for (rung[0..if (pair) @as(usize, 2) else 1], 0..) |pg, half| {
            if (half > 0) {
                p.put(cx, y0 + ry, 0x2502, theme.sep, theme.bg); // │
                cx += 2;
            }
            const name = hud.pageTitle(pg);
            const cur = pg == st.page();
            p.str(
                cx,
                y0 + ry,
                name,
                if (cur) theme.focus_fg else theme.text_dim,
                if (cur) theme.playhead_bg else theme.bg,
            );
            cx += name.len + 1;
        }
    }
}

fn drawPattern(p: *Pane, km: *const kb.Keymap, lx: usize, lw: usize, rx: usize, top: usize) void {
    var y = top;
    sec(p, lx, y, "PATTERN");
    y += 1;
    // the left column is 26 characters wide before the right one starts
    fixed(p, lx, y, "ARROWS", "field to field, PGUP/HOME");
    y += 1;
    fixed(p, lx, y, "^LT/RT", "hop N channels: CH-HOP");
    y += 1;
    // IX.4/IX.3: the two keys the wide IT side made necessary
    kv(p, lx, y, lw, km, .zone_next);
    y += 1;
    fixed(p, lx, y, "", "IT / SYNTH / SID blocks");
    y += 1;
    for ([_]kb.Action{ .it_chans_more, .it_chans_less }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    for ([_]kb.Action{
        .pattern_next,     .pattern_prev,
        .pattern_hop_next, .pattern_hop_prev,
        .goto_pattern,     .pattern_length,
        .chan_mute,        .chan_solo,
    }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    // IT's numbered row, which needs no cursor — one line for eight
    // keys, because eight `kv`s of "MUTE channel N" would say the same
    // thing eight times and push everything below them off the page.
    // The RANGE is only claimed while the eight ARE a range: this page
    // renders the live layout, so a scattered one gets the first key.
    if (km.action(.{ .special = .alt_f1 }) == .chan_mute_1 and
        km.action(.{ .special = .alt_f8 }) == .chan_mute_8)
    {
        fixed(p, lx, y, "ALT+F1-8", "MUTE channels 1-8");
        y += 1;
    } else if (km.label(.chan_mute_1).len > 0) {
        fixed(p, lx, y, km.label(.chan_mute_1), "MUTE channel 1 (1-8)");
        y += 1;
    }
    p.str(lx, y, "the HOP is P-HOP on the", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "PROJECT page; +/- auto-repeat.", theme.text_dim, theme.bg);
    y += 1;
    // VIII.2: the MAKE gate died with the creation verb — every
    // pattern number exists from load, so `+` simply walks to it
    p.str(lx, y, "EVERY pattern number exists", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "from load: '+' and ^G just", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "walk out to an empty one.", theme.text_dim, theme.bg);
    y += 2;
    sec(p, lx, y, "VIEW");
    y += 1;
    for ([_]kb.Action{ .grid_cycle, .split_toggle, .col_view, .follow_toggle, .pulse_toggle, .rail_toggle }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    sec(p, lx, y, "JAM INSTRUMENT");
    y += 1;
    for ([_]kb.Action{ .ins_prev, .ins_next, .osc_toggle }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    p.str(lx, y, "the scope shows what the", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "keyboard plays; ESC closes", theme.text_dim, theme.bg);
    y += 1;

    // right column: the editor itself
    y = top;
    sec(p, rx, y, "EDIT (the keyboard types)");
    y += 1;
    kv(p, rx, y, 30, km, .jam_toggle);
    y += 1;
    fixed(p, rx, y, "PIANO", "z/q rows enter notes");
    y += 1;
    fixed(p, rx, y, "` 1 ~ .", "note off/cut/fade/clear");
    y += 1;
    fixed(p, rx, y, "0-F", "type into the field (hex)");
    y += 1;
    fixed(p, rx, y, "LETTERS", "IT fx; hex on SID");
    y += 1;
    fixed(p, rx, y, "ENTER", "the FX PICKER: VOL, FX,");
    y += 1;
    fixed(p, rx, y, "", "and its value");
    y += 1;
    fixed(p, rx, y, "ENTER", "on an INS number: jump");
    y += 1;
    fixed(p, rx, y, "", "to it - on an empty or");
    y += 1;
    fixed(p, rx, y, "", "$40+ one, the INS-FX");
    y += 1;
    fixed(p, rx, y, "", "list (SW columns only)");
    y += 1;
    p.str(rx, y, "in JAM: arrows step channels", theme.text_dim, theme.bg);
    y += 2;
    // THE VALUE UNDER THE CURSOR, by its field (m64, s181)
    sec(p, rx, y, "CHANGE THE VALUE (SHIFT+..)");
    y += 1;
    fixed(p, rx, y, "LT/RT", "-/+ 1   note: semitone");
    y += 1;
    fixed(p, rx, y, "UP/DN", "+/- 10  note: octave");
    y += 1;
    p.str(rx, y, "10 is hex; VOL counts decimal", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "empty note: last note lands", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "vbX: LT/RT dial the vibrato", theme.text_dim, theme.bg);
    y += 2;
    // THE MARK (XII). IT's block keys, and the two sentences that make
    // the state legible: how the block grows, and how it ends.
    sec(p, rx, y, "A BLOCK (the BLOCK page)");
    y += 1;
    kv(p, rx, y, 30, km, .mark_begin);
    y += 1;
    kv(p, rx, y, 30, km, .mark_ladder);
    y += 1;
    kv(p, rx, y, 30, km, .pattern_ops);
    y += 1;
    p.str(rx, y, "the whole vocabulary is one", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "page over: mark something and", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "'?' lands on it.", theme.text_dim, theme.bg);
    y += 2;
    // XXI.d THE MARKERS (s134: the key had no line in the help — a
    // value-carrying sync point a host program receives from the
    // library when the row plays; a `.zon` fact, so [IT] refuses)
    sec(p, rx, y, "SYNC MARKER (a project fact)");
    y += 1;
    kv(p, rx, y, 30, km, .marker_set);
    y += 1;
    p.str(rx, y, "a value a host program gets", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "when the row plays; DEL clears", theme.text_dim, theme.bg);
    y += 2;
    sec(p, rx, y, "SW COLUMNS (.swm)");
    y += 1;
    fixed(p, rx, y, "+  -", "THIS column's phrase");
    y += 1;
    fixed(p, rx, y, "F6", "loop the combination");
    y += 1;
    p.str(rx, y, "the column IS the pattern;", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the header shows its number.", theme.text_dim, theme.bg);
}

/// THE BLOCK PAGE (XII.3) — the mark's whole vocabulary, on a page of
/// its own because it IS a page's worth, and '?' lands here whenever a
/// block is up. Left is how you get one, right is what you do to it.
fn drawBlock(p: *Pane, km: *const kb.Keymap, lx: usize, rx: usize, top: usize) void {
    var y = top;
    sec(p, lx, y, "THE MARK (a block)");
    y += 1;
    for ([_]kb.Action{ .mark_begin, .mark_ladder, .mark_column, .mark_end, .mark_clear }) |a| {
        kv(p, lx, y, 30, km, a);
        y += 1;
    }
    p.str(lx, y, "MARKING = still following the", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "cursor; ENTER holds it, then", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "the cursor walks off freely.", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "A block stays on ONE side of", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "the IT/SID seam.", theme.text_dim, theme.bg);
    y += 2;
    sec(p, lx, y, "ON A SID-WIZARD GRID");
    y += 1;
    p.str(lx, y, "Every verb here works on the", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "SW tracks too. A column IS a", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "phrase, so a verb runs ONCE", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "per phrase however many", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "tracks show it, and each", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "column stops at its own", theme.text_dim, theme.bg);
    y += 1;
    // s139e: this said "The clipboard never crosses between a song and
    // a phrase" — true until XII.6 (s110) turned that refusal into a
    // door. It has crossed for twenty-nine sessions: the NOTE lands,
    // converted (patsel.noteAcross), and TRANSLATE PASTE carries the
    // effects after it. m64 read the block help while the sentence
    // still said the old thing.
    p.str(lx, y, "length. A block DOES cross to", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "a song's columns - the note", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "lands converted, and TRANSLATE", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "PASTE carries the effects.", theme.text_dim, theme.bg);
    y += 2;
    y = top;
    sec(p, rx, y, "ON THE BLOCK");
    y += 1;
    kv(p, rx, y, 30, km, .pattern_ops);
    y += 1;
    p.str(rx, y, "  ^P lists them all, with their", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "  keys; no block = the whole", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "  side, marked so you see it.", theme.text_dim, theme.bg);
    y += 1;
    for ([_]kb.Action{
        .block_copy,      .block_cut,
        .block_paste,     .block_mix,
        .block_translate, .block_set_ins,
    }) |a| {
        kv(p, rx, y, 30, km, a);
        y += 1;
    }
    // XXXIV.3 — the one thing the two verbs' names cannot say
    p.str(rx, y, "  one clipboard for all DUETs", theme.text_dim, theme.bg);
    y += 1;
    if (km.label(.clip_history).len > 0) {
        fixed(p, rx, y, km.label(.clip_history), "its last 16 blocks");
        y += 1;
    }
    // XII.7 — the one line that says what TRANSLATE is FOR, next to the
    // key. The verb's own name does not tell you it crosses a seam.
    p.str(rx, y, "  translate: onto another kind", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "  of column, and the effects", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "  come too, in its language.", theme.text_dim, theme.bg);
    y += 1;
    // XXIV — the same five verbs through the SYSTEM clipboard, so two
    // DUETs (or DUET and OpenMPT) trade blocks. EVERY CHORD IS PRINTED
    // (m64, s139e: the list's key alone was here and he read the family
    // as missing): the picker is the discovery road and these are the
    // fast one — and on a machine whose OS eats the bare Option letters
    // they are the ONLY road (s139c).
    //
    // `fixed`, not `kv`: an ALT+SHIFT label is 11 characters and kv's
    // field is 7, so kv would push describe() past the 30-column
    // column and clip it mid-word. The labels still come off the LIVE
    // keymap — this family moved twice before it settled.
    fixed(p, rx, y, km.label(.sysclip_menu), "system clipboard");
    y += 1;
    p.str(rx, y, "  out to another DUET/OpenMPT", theme.text_dim, theme.bg);
    y += 1;
    for ([_]struct { a: kb.Action, w: []const u8 }{
        .{ .a = .sysclip_copy, .w = "copy out" },
        .{ .a = .sysclip_cut, .w = "cut out" },
        .{ .a = .sysclip_paste, .w = "paste in" },
        .{ .a = .sysclip_mix, .w = "... into gaps" },
        .{ .a = .sysclip_translate, .w = "... translated" },
    }) |r| {
        fixed(p, rx, y, km.label(r.a), r.w);
        y += 1;
    }
    fixed(p, rx, y, "ALT+Q/A", "semitone +/-");
    y += 1;
    fixed(p, rx, y, "+SHIFT", "... an octave");
    y += 1;
    fixed(p, rx, y, "SHIFT+..", "arrows do both too");
    y += 1;
    fixed(p, rx, y, "DEL", "clear the block");
    y += 1;
    fixed(p, rx, y, "^P only", "interpolate, reverse, roll");
    y += 1;
    p.str(rx, y, "paste lands on the FIELDS it", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "was cut from: the cursor gives", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the row and the channel only.", theme.text_dim, theme.bg);
    y += 2;
    sec(p, rx, y, "ROWS (with no block)");
    y += 1;
    fixed(p, rx, y, "DEL BKSP", "delete row, pull up");
    y += 1;
    fixed(p, rx, y, "INS", "insert row, push down");
    y += 1;
    fixed(p, rx, y, "SH+BKSP", "... the same insert");
    y += 1;
    fixed(p, rx, y, "ALT+ them", "the whole row, one side");
    y += 2;
}

fn drawSong(p: *Pane, lx: usize, rx: usize, top: usize) void {
    var y = top;
    sec(p, lx, y, "ORDER LIST");
    y += 1;
    fixed(p, lx, y, "UP/DN", "walk the list");
    y += 1;
    fixed(p, lx, y, "LT/RT", "cross to the CHANNELS");
    y += 1;
    // (no "(hex)" — the KEY says it: the alphabet is the receipt)
    fixed(p, lx, y, "0-F", "type the pattern number");
    y += 1;
    fixed(p, lx, y, "+  -", "the +++ / --- marks");
    y += 1;
    fixed(p, lx, y, "SH+ARR", "count it up/down (1 / 10)");
    y += 1;
    fixed(p, lx, y, "n", "another of THIS pattern");
    y += 1;
    fixed(p, lx, y, "INS", "... and so do INS and");
    y += 1;
    fixed(p, lx, y, "SH+BKSP", "SHIFT+BACKSPACE");
    y += 1;
    fixed(p, lx, y, "N", "a NEW section: the unused");
    y += 1;
    fixed(p, lx, y, "", "pattern, or a fresh one");
    y += 1;
    fixed(p, lx, y, "DEL BKSP", "drop this position");
    y += 1;
    fixed(p, lx, y, "ENTER", "edit that order's pattern");
    y += 1;
    fixed(p, lx, y, "F7", "play the song FROM HERE");
    y += 2;
    p.str(lx, y, "the strip is what PLAYS in each", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "pattern: PCM ice, SID amber.", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "a dim PAT number is a repeat.", theme.text_dim, theme.bg);

    y = top;
    sec(p, rx, y, "CHANNELS");
    y += 1;
    fixed(p, rx, y, "0-9", "VOL or PAN, 0-64");
    y += 1;
    fixed(p, rx, y, "L M R", "hard left/centre/right");
    y += 1;
    fixed(p, rx, y, "S", "surround");
    y += 1;
    fixed(p, rx, y, "ENTER", "on MUTE: silence it");
    y += 2;
    p.str(rx, y, "the table shows the columns", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the grid draws - as long as", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the song is wide, no more.", theme.text_dim, theme.bg);
    y += 2;
    // s61: the SID rows are EDITABLE here now, so the help says the
    // gesture instead of pointing somewhere else
    p.str(rx, y, "SID rows: SHIFT+arrows or", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "L/M/R place the chip. Its", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "type is on the PROJECT page.", theme.text_dim, theme.bg);
    y += 2;
    sec(p, rx, y, "SWM SONG (TAB)");
    y += 1;
    fixed(p, rx, y, "0-9", "edit the entry's number");
    y += 1;
    fixed(p, rx, y, "t v s", "transpose / vol / tempo");
    y += 1;
    fixed(p, rx, y, "j u", "jump (a ROW) / subtune");
    y += 1;
    fixed(p, rx, y, "+  -", "the rule / the END");
    y += 1;
    fixed(p, rx, y, "n N DEL", "repeat / new / drop");
    y += 1;
    fixed(p, rx, y, "INS", "repeat too (SH+BKSP)");
    y += 1;
    fixed(p, rx, y, "ENTER", "open ptn / follow jump");
    y += 1;
    fixed(p, rx, y, "", "... or LIST the kinds");
    y += 1;
    fixed(p, rx, y, "SH+ENTER", "the WHOLE ROW on the grid");
    y += 1;
    // s179: the IT list's "F7 play the song FROM HERE", one face over
    fixed(p, rx, y, "F7", "play from THIS row");
    y += 1;
    fixed(p, rx, y, "^P", "that list, from any cell");
    y += 1;
    fixed(p, rx, y, "SH+ARR", "count up/down (1 / 10)");
    y += 1;
    // the SUBTUNE line is one UP from the matrix, and the button on it
    // is the only way to make another set of orderlists
    fixed(p, rx, y, "UP", "at the top: SUBTUNE");
    y += 1;
    fixed(p, rx, y, "SH+LT/RT", "... pick one (F5 plays it)");
    y += 1;
    fixed(p, rx, y, "N", "there: a NEW subtune");
    y += 1;
    // s80: the tempo pane and the TEMPO field
    fixed(p, rx, y, "RIGHT", "past tracks: TEMPO pane");
    y += 1;
    fixed(p, rx, y, "", "... the FX $12/$15 grooves");
    y += 1;
    fixed(p, rx, y, "ENTER", "on TEMPO: funktempo on/off");
    y += 2;
    p.str(rx, y, "the keys are the glyphs", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the cells show; jumps", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "read as row numbers.", theme.text_dim, theme.bg);
    y += 2;
    p.str(rx, y, "EVERY TRACK ENDS in an END", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "or a JUMP, as SID-Wizard's", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "own do. That row takes only", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "the other one; anything else", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "you place lands ABOVE it,", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "and DEL keeps it. Below a", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "shorter track, typing adds", theme.text_dim, theme.bg);
    y += 1;
    p.str(rx, y, "a row at its own end.", theme.text_dim, theme.bg);
}

/// What a D## and a K## editor share: the faces, the tables, the MOD and
/// MACRO vocabulary. Answers the row after it.
fn drawSynthEditor(p: *Pane, rx: usize, top: usize, title: []const u8, tables: []const u8) usize {
    var y = top;
    sec(p, rx, y, title);
    y += 1;
    fixed(p, rx, y, "UP+strip", "VOICE TABLES MOD MACRO");
    y += 1;
    fixed(p, rx, y, "arrows", tables);
    y += 1;
    fixed(p, rx, y, "UP", "row 00 up: the CLOCK");
    y += 1;
    fixed(p, rx, y, "f", "follow the playhead");
    y += 1;
    // XIII.c — the MOD face's own two lines: the vocabulary picker and
    // the panel that says which layer moved a value
    fixed(p, rx, y, "ENTER", "MOD: pick source/dest");
    y += 1;
    fixed(p, rx, y, "MOD foot", "base|held|mod|final, live");
    y += 1;
    // XIII.e — where the PATTERN's own two numbers land. The face is
    // the only place that says which parameter a `Zxx` moves, so the
    // help names it rather than leaving the command unexplained.
    fixed(p, rx, y, "MACRO", "SFx/Zxx + the vol column");
    y += 1;
    p.str(rx, y, "armed in SETUP (PROJECT)", theme.text_dim, theme.bg);
    y += 2;
    return y;
}

/// The INS page, for the list the cursor is on: `only` = that list's kind,
/// null = every kind (docs/keys.md). m64 (XXXIV.2): a SID-Wizard instrument
/// has no ITS envelopes and no samples, so its help names neither.
fn drawInstruments(
    p: *Pane,
    km: *const kb.Keymap,
    only: ?hud.RackSec,
    lx: usize,
    lw: usize,
    rx: usize,
    rw: usize,
    top: usize,
) void {
    const is = struct {
        fn any(o: ?hud.RackSec, kinds: []const hud.RackSec) bool {
            const k = o orelse return true;
            return std.mem.indexOfScalar(hud.RackSec, kinds, k) != null;
        }
    };
    const sw = is.any(only, &.{ .pool, .bank });
    const smp = is.any(only, &.{.smp});
    const iti = is.any(only, &.{.iti});

    // s62, m64: *"it is arranged a bit strange. We could do better and
    // use the width"* — the seam is a MEANING: **left is the LIST and
    // the verbs that act on a slot from it; right is what happens once
    // you step INTO one.**
    var y = top;
    sec(p, lx, y, "THE INSTRUMENT LIST");
    y += 1;
    fixed(p, lx, y, "UP/DOWN", "pick a slot");
    y += 1;
    fixed(p, lx, y, "END", "the last slot in use");
    y += 1;
    fixed(p, lx, y, "TAB", "next list (I P S W D K)");
    y += 1;
    // the same walk on IT's instrument-list key, and the difference is
    // the whole reason both exist: TAB's cycle leaves for the pattern
    // grid at the end, F4's comes back round to the first list
    if (km.label(.page_rack).len > 0) {
        fixed(p, lx, y, km.label(.page_rack), "... and it never leaves");
        y += 1;
    }
    fixed(p, lx, y, "ZSXDCV..", "jam it - lower octave");
    y += 1;
    fixed(p, lx, y, "Q2W3ER..", "... upper octave");
    y += 1;
    for ([_]kb.Action{ .octave_down, .octave_up }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    fixed(p, lx, y, "SH+SPACE", "all notes off");
    y += 2;
    // XXXIV.2: `^P` first — it is the one key that names all the others.
    // The labels come off the LIVE keymap.
    sec(p, lx, y, "WHAT YOU CAN DO WITH A SLOT");
    y += 1;
    if (km.label(.pattern_ops).len > 0) {
        fixed(p, lx, y, km.label(.pattern_ops), "ALL of it, as a list");
        y += 1;
    }
    // XXXII, XXXIV.3: the block keys again — the page picks what they
    // copy, one clipboard holds it — and ^D is DUPLICATE beside them, so
    // the two never read as one verb.
    if (km.label(.block_copy).len > 0) {
        fixed(p, lx, y, km.label(.block_copy), "COPY it (to any DUET)");
        y += 1;
    }
    if (km.label(.block_paste).len > 0) {
        fixed(p, lx, y, km.label(.block_paste), "PASTE over it, ^Z undoes");
        y += 1;
    }
    if (km.label(.clip_history).len > 0) {
        fixed(p, lx, y, km.label(.clip_history), "PASTE an older one");
        y += 1;
    }
    fixed(p, lx, y, "^D", "DUPLICATE to a free slot");
    y += 1;
    // M27's two verbs. CLEAR never renumbers — that is the whole block —
    // so the help says so where the key is named rather than leaving
    // "DELETE" to imply it does.
    fixed(p, lx, y, "BKSP", "CLEAR it (nothing moves)");
    y += 1;
    fixed(p, lx, y, "DEL", "CLEAR + wipe its notes");
    y += 2;
    sec(p, lx, y, "ONLY IN THAT LIST");
    y += 1;
    fixed(p, lx, y, "IMPORT", "parts -> next free slot");
    y += 1;
    if (sw) {
        fixed(p, lx, y, "", "S## W## keep their number");
        y += 1;
        fixed(p, lx, y, "... ALL", "a whole tune's, one ^Z");
        y += 1;
    }
    if (iti) {
        fixed(p, lx, y, "NEW", "an I## from a sample");
        y += 1;
    }
    y += 1;
    sec(p, lx, y, "THE SLOT'S BUTTONS  (detail pane)");
    y += 1;
    fixed(p, lx, y, "CLEAR", "blank it, nothing moves");
    y += 1;
    fixed(p, lx, y, "CLR+NOTES", "... and wipe its cells");
    y += 1;
    if (sw or smp) {
        fixed(p, lx, y, "LOAD", "a file INTO this slot");
        y += 1;
        fixed(p, lx, y, "SAVE", if (only == null) ".swi / .wav out of it" else if (smp) "a .wav out of it" else "a .swi out of it");
        y += 1;
    }
    y += 1;
    sec(p, lx, y, "IMPORT  (.swm ins / .it sample)");
    y += 1;
    fixed(p, lx, y, "UP/DOWN", "walk that module's parts");
    y += 1;
    fixed(p, lx, y, "SPACE", "audition it where it lies");
    y += 1;
    // both roads to the audition octave: the tracker's brackets and
    // the file dialog's shifted arrows (s46) — the popup's own chip
    // has room for one of them, so the help names the pair
    fixed(p, lx, y, "[ ]", "the audition octave");
    y += 1;
    fixed(p, lx, y, "SH+UP/DN", "(same, the dialog's)");
    y += 1;
    if (sw) {
        fixed(p, lx, y, "c", "+CHORDS: bring the chord");
        y += 1;
    }
    fixed(p, lx, y, "ENTER", "take it (list stays up)");
    y += 1;
    if (sw) {
        p.str(lx, y, "only instruments that ARP a", theme.text_dim, theme.bg);
        y += 1;
        p.str(lx, y, "chord ($7F) bring one along;", theme.text_dim, theme.bg);
        y += 1;
    }
    p.str(lx, y, "a SAMPLE brings all of itself", theme.text_dim, theme.bg);

    // ---- right column: what happens once you step INTO a slot. Every
    // editor lives here, and the keys they SHARE close the column.
    y = top;
    if (sw) {
        sec(p, rx, y, "THE SWI EDITOR  (S## W##)");
        y += 1;
        fixed(p, rx, y, "arrows", "params, then tables");
        y += 1;
        fixed(p, rx, y, "0-9 A-F", "type hex");
        y += 1;
        fixed(p, rx, y, "ENTER", "toggle / pick a special");
        y += 1;
        fixed(p, rx, y, "INS", "add a row above, and so");
        y += 1;
        fixed(p, rx, y, "SH+BKSP", "does SHIFT+BACKSPACE");
        y += 1;
        fixed(p, rx, y, "SH+arrow", "nudge the value");
        y += 1;
        fixed(p, rx, y, "BKSP DEL", "delete the row");
        y += 1;
        fixed(p, rx, y, "g", "gate-off marker");
        y += 1;
        // XXXIV.3c: the two keys the left column gives the whole slot mean
        // the table or the chord the cursor is in here
        if (km.label(.block_copy).len > 0) {
            fixed(p, rx, y, km.label(.block_copy), "copy THIS table / chord");
            y += 1;
        }
        if (km.label(.block_paste).len > 0) {
            fixed(p, rx, y, km.label(.block_paste), "one over THIS one");
            y += 1;
        }
        const save = km.labelAll(.project_save);
        // XVII — the instrument is IN the project, so the project's own
        // save is what stores it. Since s157 that is all the key does here
        // (SETTLED): a .swi COPY for elsewhere is the slot's [SAVE] button
        fixed(p, rx, y, if (save.len > 0) save else "F10", "save the project");
        y += 2;
    }
    if (smp) {
        sec(p, rx, y, "THE SAMPLE EDITOR  (P##)");
        y += 1;
        fixed(p, rx, y, "arrows", "name/tuning/loop/vib");
        y += 1;
        fixed(p, rx, y, "digits", "type; ENTER switches");
        y += 1;
        fixed(p, rx, y, "z", "snap a zero crossing");
        y += 1;
        fixed(p, rx, y, "SH+arrow", "nudge (C5: a semitone)");
        y += 1;
        kv(p, rx, y, rw, km, .export_sample);
        y += 1;
        p.str(rx, y, "a sample lives in the .it -", theme.text_dim, theme.bg);
        y += 1;
        p.str(rx, y, "the PROJECT save writes it", theme.text_dim, theme.bg);
        y += 2;
    }
    if (iti) {
        sec(p, rx, y, "THE I## EDITOR");
        y += 1;
        fixed(p, rx, y, "UP+strip", "GENERAL MAP VOL PAN PITCH");
        y += 1;
        fixed(p, rx, y, "MAP: a", "spread it to every key");
        y += 2;
        sec(p, rx, y, "ITS ENVELOPES (VOL/PAN/PITCH)");
        y += 1;
        fixed(p, rx, y, "UP/DOWN", "walk nodes  L/R: tick|val");
        y += 1;
        fixed(p, rx, y, "SH+arrow", "DRAG the node, 2D");
        y += 1;
        fixed(p, rx, y, "ENTER", "+node (midpoint)");
        y += 1;
        fixed(p, rx, y, "BKSP", "-node");
        y += 1;
        fixed(p, rx, y, "s S l L", "sustain/loop band on node");
        y += 1;
        fixed(p, rx, y, "e c f", "on/off carry filter");
        y += 2;
    }
    // XIII.b / XIV — the two synths' faces, one body: their lists are
    // shown only while a slot is armed, which is why the last line says so.
    if (is.any(only, &.{.dust})) y = drawSynthEditor(p, rx, y, "THE D## EDITOR (DUST)", "4 tables, one tab");
    if (is.any(only, &.{.dusk})) y = drawSynthEditor(p, rx, y, "THE K## EDITOR (DUSK)", "3 tables, one tab");
    // "BOTH EDITORS" was true when there were two; this column names
    // four, so the heading had to stop counting
    sec(p, rx, y, "IN EVERY EDITOR");
    y += 1;
    fixed(p, rx, y, "RIGHT", "or ENTER: step in");
    y += 1;
    fixed(p, rx, y, "ESC", "back to the list");
    y += 1;
    fixed(p, rx, y, "LEFT", "... off the 1st field");
    y += 1;
    fixed(p, rx, y, "SPACE", "JAM on/off (piano)");
    y += 1;
    fixed(p, rx, y, "[ ]", "its octave");
    y += 1;
    kv(p, rx, y, 32, km, .osc_toggle); // 31 wide with its default key
    y += 1;
    p.str(rx, y + 1, "... or the [OSC] button in", theme.text_dim, theme.bg);
    p.str(rx, y + 2, "the slot's own button row;", theme.text_dim, theme.bg);
    p.str(rx, y + 3, "the line under the fields", theme.text_dim, theme.bg);
    p.str(rx, y + 4, "reads the value back to you", theme.text_dim, theme.bg);
}

/// s62: this page listed TWO buttons on a page that has had eight since
/// IV.3's three activity rows, and its one save line said ".zon+.it" —
/// true in a duet and wrong in the other three modes. The verbs and what
/// SAVE writes are the two things a reader actually comes here for, so
/// they get the room; the mode badge is named as the thing that decides.
fn drawProject(p: *Pane, km: *const kb.Keymap, lx: usize, lw: usize, top: usize) void {
    _ = lw;
    _ = km;
    var y = top;
    sec(p, lx, y, "THE PROJECT PAGE");
    y += 1;
    fixed(p, lx, y, "ARROWS", "move focus - a short window scrolls the page along");
    y += 1;
    fixed(p, lx, y, "ENTER", "edit a field, or run a button (ESC reverts text)");
    y += 1;
    fixed(p, lx, y, "SHIFT+..", "LT/RT nudge 1, UP/DN nudge 10 - switches walk too");
    y += 1;
    fixed(p, lx, y, "digits", "type into SPEED / TEMPO / IT CHANNELS / CH-HOP");
    y += 1;
    p.str(lx + 9, y, "the line under the fields says what the focused one does", theme.text_dim, theme.bg);
    y += 2;
    // s62, m64: *"'THE VERB ROWS' — that is again more developer slang.
    // What should a music editor think when reading it? These are just
    // buttons here."* Right: "verb rows" is IV.3's design language for
    // the three-row grouping, and a reader sees buttons that touch
    // FILES. SAVE keeps its own block below because it is not a list of
    // buttons — it is one button answered four ways.
    sec(p, lx, y, "FILE OPERATIONS");
    y += 1;
    fixed(p, lx, y, "OPEN", "any supported file - it REPLACES this session");
    y += 1;
    fixed(p, lx, y, "NEW", "a fresh duet    NEW IT  a bare Impulse song");
    y += 1;
    fixed(p, lx, y, "NEW SWM..", "a SID tune: pick .swm / .sws / .swt / .swq");
    y += 1;
    fixed(p, lx, y, "+CO-PLAY", "add the other half; once paired it DROPS it again");
    y += 1;
    // XXXIII THE RECENT LIST (s177)
    fixed(p, lx, y, "RECENT", "the songs opened or saved last, listed under FILES");
    y += 1;
    p.str(lx + 9, y, "ENTER opens one, DEL (or BKSP) takes it off the list", theme.text_dim, theme.bg);
    y += 1;
    fixed(p, lx, y, "EXPORT", "WAV renders audio (^E) - SID writes the SID columns");
    y += 1;
    p.str(lx + 9, y, "out as a real SID-Wizard module", theme.text_dim, theme.bg);
    y += 2;
    // WHAT SAVE WRITES IS THE MODE BADGE'S ANSWER, and the badge is on
    // screen while you read this — the header's right edge
    sec(p, lx, y, "WHAT SAVE WRITES  (the badge top-right says which)");
    y += 1;
    fixed(p, lx, y, "[DUET]", "the .zon project + its .it song (+ a changed .swm)");
    y += 1;
    fixed(p, lx, y, "[IT]", "the .it, and only it");
    y += 1;
    fixed(p, lx, y, "[SWM]", "the module, and only it");
    y += 1;
    fixed(p, lx, y, "[CO]", "the project, both halves saved with it");
    y += 1;
    p.str(lx + 9, y, "SAVE AS picks a new name; the first save always asks", theme.text_dim, theme.bg);
    y += 2;
    sec(p, lx, y, "SETUP  (one row per SID chip)");
    y += 1;
    fixed(p, lx, y, "SHIFT+..", "LT/RT walks a chip off > 8580 > 6581 > off");
    y += 1;
    p.str(lx + 9, y, "on its PAN: LT/RT nudge 5, UP/DN jump a whole stop", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "a chip that is ON adds three SID columns to the grid", theme.text_dim, theme.bg);
    y += 2;
    // s64 — the knob and the meter that answers it, together, because
    // one is only legible next to the other
    sec(p, lx, y, "QUALITY  (the SIDS header row) + the CPU %");
    y += 1;
    fixed(p, lx, y, "SHIFT+..", "LT/RT walks FAST > INTERP > RESAMPLE");
    y += 1;
    p.str(lx + 9, y, "how reSID turns the chip's 1 MHz into 48 kHz:", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "FAST costs a quarter of INTERP and aliases;", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "RESAMPLE band-limits it away for 16% more than", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "INTERP. One knob, every chip.", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "CPU % (top right) is what PLAYBACK costs: the audio", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "callback's share of its own budget - 100% drops out.", theme.text_dim, theme.bg);
    y += 2;
    // s166 THE COLOUR SCHEMES — the one switch on this page that is the
    // user's, not the song's, and the section says so
    sec(p, lx, y, "COLOURS  (the first row, right end)");
    y += 1;
    fixed(p, lx, y, "SHIFT+..", "LT/RT walks the ring, DUET first:");
    y += 1;
    inline for (SCHEME_WALK) |line| {
        p.str(lx + 9, y, line, theme.text_dim, theme.bg);
        y += 1;
    }
    p.str(lx + 9, y, "the whole screen repaints at once; the pick is kept", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx + 9, y, "for this machine, never saved in a song.", theme.text_dim, theme.bg);
}

/// The COLOURS ring as the help names it, built from the table so a new
/// scheme can never be missing from the page that teaches the switch —
/// four names a line, so ten schemes still fit the column.
const SCHEME_WALK = blk: {
    const per = 4;
    const n = (theme.SCHEMES.len + per - 1) / per;
    var lines: [n][]const u8 = undefined;
    for (0..n) |l| {
        var out: []const u8 = "";
        for (theme.SCHEMES[l * per .. @min(theme.SCHEMES.len, (l + 1) * per)], 0..) |sc, i|
            out = out ++ (if (i > 0) " > " else "") ++ sc.name;
        lines[l] = out ++ (if (l + 1 < n) " >" else "");
    }
    const final = lines;
    break :blk final;
};

fn drawVolfx(p: *Pane, km: *const kb.Keymap, lx: usize, lw: usize, rx: usize, top: usize) void {
    var y = top;
    sec(p, lx, y, "THE MIXER (a studio console)");
    y += 1;
    // the three sideways moves in order of stride: one strip, CH-HOP
    // strips, a whole section
    fixed(p, lx, y, "LT/RT", "walk strips, any zone");
    y += 1;
    fixed(p, lx, y, "^LT/RT", "hop CH-HOP strips at once");
    y += 1;
    for ([_]kb.Action{ .zone_prev, .zone_next }) |a| {
        kv(p, lx, y, lw, km, a);
        y += 1;
    }
    fixed(p, lx, y, "", "CHANNELS/CHIPS/SYNTHS/OUT");
    y += 1;
    fixed(p, lx, y, "UP/DN", "walk the strip's rows");
    y += 1;
    fixed(p, lx, y, "+/-", "fine nudge, SH+UP/DN big");
    y += 1;
    fixed(p, lx, y, "", "hold a nudge to SWEEP");
    y += 1;
    fixed(p, lx, y, "ENTER b", "bypass (a nudge ARMS it)");
    y += 1;
    fixed(p, lx, y, "0", "0 dB / flat / defaults");
    y += 1;
    fixed(p, lx, y, "m s", "mute/solo this strip (^M)");
    y += 2;
    p.str(lx, y, "CH strips are the song's own", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "VOL/PAN 0-64; the dB knobs are", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "the .zon's. EQ: 120 Hz shelf,", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "1.2 kHz, 8 kHz shelf, +-12 dB.", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "DYN is the master chain: EQ >", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "fader > COMP > LIMITER, its GR", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "bars hanging. Every stage is BORN", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "BYPASSED: untouched is identical.", theme.text_dim, theme.bg);
    y += 1;
    // XIII.b+ — the SYN strips only exist while a slot is armed, so the
    // page says what they ARE rather than where they went
    p.str(lx, y, "DUST strips (one per armed", theme.text_dim, theme.bg);
    y += 1;
    p.str(lx, y, "slot) carry their own PAN here.", theme.text_dim, theme.bg);

    // THE SEND FX (M32) — the same seam the instruments page uses: the
    // left column is the strips themselves, the right one is what
    // happens once you send them somewhere
    var ry = top;
    sec(p, rx, ry, "SEND FX (TAB from the mixer)");
    ry += 1;
    fixed(p, rx, ry, "TAB", "strips, sends, the units");
    ry += 1;
    fixed(p, rx, ry, "A B C D", "one send per unit, 0-100");
    ry += 1;
    fixed(p, rx, ry, "+/-", "nudge 1, SH+UP/DN 10");
    ry += 1;
    fixed(p, rx, ry, "ENTER", "a send off, and back");
    ry += 1;
    fixed(p, rx, ry, "a", "this send on EVERY strip");
    ry += 1;
    fixed(p, rx, ry, "0", "send off / knob to default");
    ry += 1;
    fixed(p, rx, ry, "ENTER b", "on a unit: its BYPASS");
    ry += 1;
    fixed(p, rx, ry, "m s", "mute / solo this strip");
    ry += 1;
    fixed(p, rx, ry, "s", "a unit: all RETURNS alone");
    ry += 2;
    p.str(rx, ry, "EVERY UNIT HAS A RETURN STRIP: its", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "own bar, LEVEL, MUTE, SOLO and EQ.", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "BYPASS stops the unit; MUTE drops", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "what comes back and lets it ring.", theme.text_dim, theme.bg);
    ry += 2;
    p.str(rx, ry, "DELAY: echo. TIME counts ROWS, so", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "it follows the song's tempo; MODE", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "PING bounces it left to right.", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "REVERB: SPACE picks ROOM/PLATE/HALL", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "- DECAY how long, DAMP how dark.", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "CHORUS: 2-4 sweeping copies; heavy", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "FDBK flanges. DRIVE: distortion,", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "CRUSH is the C64 one. DUCK bows a", theme.text_dim, theme.bg);
    ry += 2;
    p.str(rx, ry, "return under the dry mix.", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "A send taps the strip AFTER its own", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "fader, pan and EQ; the returns land", theme.text_dim, theme.bg);
    ry += 1;
    p.str(rx, ry, "in the mix before the MASTER chain.", theme.text_dim, theme.bg);
}

fn drawViz(p: *Pane, lx: usize, top: usize) void {
    var y = top;
    sec(p, lx, y, "VISUALIZER");
    y += 1;
    fixed(p, lx, y, "LT/RT", "cycle VU BARS / SPECTRUM / SCOPE / PLASMA");
    y += 1;
    fixed(p, lx, y, "UP/DN", "bar style NORMAL / SCANLINES / GAP");
    y += 1;
    p.str(lx + 9, y, "(on VU BARS + SPECTRUM)", theme.text_dim, theme.bg);
    y += 2;
    p.str(lx, y, "DUO + COPPER are parked (--viz reaches them)", theme.text_dim, theme.bg);
}

fn kv(p: *Pane, x: usize, y: usize, maxw: usize, km: *const kb.Keymap, a: kb.Action) void {
    var buf: [64]u8 = undefined;
    // ALL bindings, not just the first — F-key and ^-chord
    // alternatives were invisible here (m64's session-12 catch)
    const lab = km.labelAll(a);
    const s = if (lab.len == 0)
        std.fmt.bufPrint(&buf, "(unbound)  {s}", .{kb.describe(a)}) catch return
    else
        std.fmt.bufPrint(&buf, "{s:<7}  {s}", .{ lab, kb.describe(a) }) catch return;
    const clipped = s[0..@min(s.len, maxw)];
    p.str(x, y, clipped, if (lab.len == 0) theme.text_dim else theme.text, theme.bg);
    if (lab.len > 0) p.str(x, y, lab[0..@min(lab.len, maxw)], theme.accent_hot, theme.bg);
}

// ------------------------------------------------------------------ tests

const tt = std.testing;

// THE PANE is the whole scrolling mechanism, so it is what gets tested:
// it must draw only inside its window, and it must report how far the
// page reached whether or not any of it was visible.
test "help pane: clips to the window, and measures the whole page" {
    var c = try TextCanvas.init(tt.allocator, 20, 8);
    defer c.deinit();
    // logical rows 0..2 land on canvas rows 1..3
    var p = Pane{ .c = &c, .top = 1, .bot = 4, .dy = 1 };
    p.str(0, 0, "AAA", theme.text, theme.bg);
    p.str(0, 2, "CCC", theme.text, theme.bg);
    p.str(0, 3, "DDD", theme.text, theme.bg); // one past the window
    p.str(0, 9, "JJJ", theme.text, theme.bg); // far past it
    try tt.expectEqual(@as(u21, 'A'), c.cells[1 * 20].ch);
    try tt.expectEqual(@as(u21, 'C'), c.cells[3 * 20].ch);
    try tt.expectEqual(@as(u21, 0), c.cells[4 * 20].ch); // not drawn...
    try tt.expectEqual(@as(usize, 10), p.reach); // ... but counted

    // a MEASURING pane (bot == top) draws nothing at all and still counts
    var probe = Pane{ .c = &c };
    probe.str(0, 0, "XXX", theme.text, theme.bg);
    probe.put(0, 5, 'Z', theme.text, theme.bg);
    try tt.expectEqual(@as(usize, 6), probe.reach);
    try tt.expectEqual(@as(u21, 'A'), c.cells[1 * 20].ch); // untouched

    // SCROLLED: two rows up, so logical 2 is the first visible one
    c.clear();
    var s = Pane{ .c = &c, .top = 1, .bot = 4, .dy = 1 - 2 };
    s.str(0, 0, "AAA", theme.text, theme.bg); // scrolled off the top
    s.str(0, 2, "CCC", theme.text, theme.bg);
    try tt.expectEqual(@as(u21, 'C'), c.cells[1 * 20].ch);
    try tt.expectEqual(@as(u21, 0), c.cells[3 * 20].ch);
}

/// The popup's body rows, as text — the test surface for scrolling.
fn bodyLines(c: *const TextCanvas, out: *[64][80]u8) usize {
    const bh: usize = @min(c.h -| 2, 22);
    const y0 = (c.h - bh) / 2;
    const h = bodyHeight(bh);
    for (0..h) |i| {
        for (0..@min(c.w, 80)) |x| {
            const ch = c.cells[(y0 + 3 + i) * c.w + x].ch;
            out[i][x] = if (ch == 0 or ch > 127) ' ' else @intCast(ch);
        }
    }
    return h;
}

// SCROLLING, end to end. The tracker itself refuses a terminal under
// 24 rows (where every page happens to fit today), but the drawing does
// not — so a short canvas is how the overflow path gets exercised at
// all, and it is the path every future page addition will land on.
test "help: a page taller than the window scrolls, and stops at its end" {
    var c = try TextCanvas.init(tt.allocator, 80, 16); // body = 10 rows
    defer c.deinit();
    const km = kb.default();
    var st = hud.State{};
    st.help_open = true;
    st.help_page = 4; // INSTRUMENTS, the tallest

    const max = maxScroll(&c, &st, &km);
    try tt.expect(max > 0); // it really does overflow this window

    var top: [64][80]u8 = undefined;
    var mid: [64][80]u8 = undefined;
    var end: [64][80]u8 = undefined;

    c.clear();
    draw(&c, &st, &km);
    const h = bodyLines(&c, &top);

    st.help_scroll = 3;
    c.clear();
    draw(&c, &st, &km);
    _ = bodyLines(&c, &mid);
    // scrolling by 3 puts the old row 3 where row 0 was
    try tt.expectEqualSlices(u8, &top[3], &mid[0]);

    // ... and past the end it CLAMPS rather than emptying the page:
    // scroll = 9999 shows exactly the scroll = max view (comparing the
    // two draws directly keeps this true at ANY page height — indexing
    // the unscrolled capture at `max` broke the day a page outgrew the
    // window by more than the window)
    var end_exact: [64][80]u8 = undefined;
    st.help_scroll = max;
    c.clear();
    draw(&c, &st, &km);
    _ = bodyLines(&c, &end_exact);
    st.help_scroll = 9999;
    c.clear();
    draw(&c, &st, &km);
    _ = bodyLines(&c, &end);
    try tt.expectEqualSlices(u8, &end_exact[0], &end[0]);
    var blank = true;
    for (end[h - 1]) |ch| {
        if (ch != ' ') blank = false;
    }
    try tt.expect(!blank); // the last visible row still has content
}

// THE INVARIANT the pane exists for (GOTCHAS: "a help page has an
// 18-row budget and nothing enforces it"). Now something does: every
// page, at the SMALLEST terminal the tracker runs in, must put every
// glyph inside the popup's own frame. A page that grows past the window
// scrolls; it can never again draw through the border onto the screen
// behind.
test "help: no page draws outside its frame, at the minimum terminal" {
    var c = try TextCanvas.init(tt.allocator, 80, 24);
    defer c.deinit();
    const km = kb.default();
    var st = hud.State{};
    st.help_open = true;

    const bw: usize = @min(c.w -| 4, BODY_W);
    const bh: usize = @min(c.h -| 2, 22);
    const x0 = (c.w - bw) / 2;
    const y0 = (c.h - bh) / 2;

    for (0..N_PAGES) |page| {
        st.help_page = @intCast(page);
        // ... and from every scroll position, including past the end
        for ([_]usize{ 0, 1, 4, 99 }) |scroll| {
            st.help_scroll = scroll;
            c.clear();
            draw(&c, &st, &km);
            for (0..c.h) |y| {
                for (0..c.w) |x| {
                    if (c.cells[y * c.w + x].ch == 0) continue;
                    const inside = x >= x0 and x < x0 + bw and y >= y0 and y < y0 + bh;
                    if (!inside) {
                        std.debug.print(
                            "help page {d} scroll {d}: glyph at ({d},{d}) outside the frame\n",
                            .{ page, scroll, x, y },
                        );
                        return error.DrewOutsideFrame;
                    }
                }
            }
        }
    }
}

// ... and its s49 half: no page may need the CUT either. The frame test
// above cannot see a left column writing into the right one — both are
// inside the frame — and that is precisely how "type the pattern number
// (hex)" spent a session overwriting the CHANNELS column beside it. The
// Pane cuts such a line now; this says the cut never has to fire, at the
// tightest terminal and on every page.
test "help: no page outgrows its own column" {
    var c = try TextCanvas.init(tt.allocator, 80, 24);
    defer c.deinit();
    const km = kb.default();
    var st = hud.State{};
    st.help_open = true;
    const bw: usize = @min(c.w -| 4, BODY_W);
    const x0 = (c.w - bw) / 2;

    for (0..N_PAGES) |page| {
        st.help_page = @intCast(page);
        var probe = Pane{ .c = &c };
        drawBody(&probe, &st, &km, @intCast(page), bw, x0);
        if (probe.overrun) {
            std.debug.print("help page {d}: a line outgrew its column\n", .{page});
            return error.ColumnOverrun;
        }
    }
}

// XXXIV.2 (m64): on a SID-Wizard instrument the page had ITS envelopes and
// samples on it. The popup shows the selected list's kind; the generated
// docs/keys.md still shows all of them.
test "help: the INS page names what applies to the selected list, the docs every kind" {
    const km = kb.default();
    var st = hud.State{};
    const Row = struct { text: []const u8, on: []const hud.RackSec };
    const rows = [_]Row{
        .{ .text = "THE SWI EDITOR", .on = &.{ .pool, .bank } },
        .{ .text = "THE SAMPLE EDITOR", .on = &.{.smp} },
        .{ .text = "THE I## EDITOR", .on = &.{.iti} },
        .{ .text = "ITS ENVELOPES", .on = &.{.iti} },
        .{ .text = "THE D## EDITOR", .on = &.{.dust} },
        .{ .text = "THE K## EDITOR", .on = &.{.dusk} },
        .{ .text = "+CHORDS", .on = &.{ .pool, .bank } },
        .{ .text = "a whole tune's", .on = &.{ .pool, .bank } },
        .{ .text = "an I## from a sample", .on = &.{.iti} },
        .{ .text = "a file INTO this slot", .on = &.{ .smp, .pool, .bank } },
        // ... and what every kind keeps
        .{ .text = "ALL of it, as a list", .on = &hud.RACK_SEC_ORDER },
        .{ .text = "IN EVERY EDITOR", .on = &hud.RACK_SEC_ORDER },
    };
    for (hud.RACK_SEC_ORDER) |sec_| {
        var c = try TextCanvas.init(tt.allocator, BODY_W, 80);
        defer c.deinit();
        var pane = Pane{ .c = &c, .bot = 80 };
        pane.edge = BODY_W - 2;
        pane.split = 38;
        drawInstruments(&pane, &km, sec_, 3, 33, 38, BODY_W - 41, 0);
        try tt.expect(!pane.overrun);
        const text = try c.dumpAlloc(tt.allocator);
        defer tt.allocator.free(text);
        for (rows) |r| {
            const want = std.mem.indexOfScalar(hud.RackSec, r.on, sec_) != null;
            if ((std.mem.indexOf(u8, text, r.text) != null) != want) {
                std.debug.print("help INS on {s}: \"{s}\" wanted {}\n", .{ hud.secTag(sec_), r.text, want });
                return error.WrongKind;
            }
        }
    }
    const all = try dumpPages(tt.allocator, &st, &km);
    defer tt.allocator.free(all);
    for (rows) |r| try tt.expect(std.mem.indexOf(u8, all, r.text) != null);
}
