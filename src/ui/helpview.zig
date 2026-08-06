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

pub const N_PAGES: u8 = 7;
const NAMES = [N_PAGES][]const u8{
    "GLOBAL", "PROJ", "SONG", "PATTERN", "INS", "VOLFX", "VIZ",
};

/// The help page a view jumps to when '?' opens (GLOBAL is one ◀ away).
pub fn pageIndexFor(p: hud.Page) u8 {
    return switch (p) {
        .project => 1,
        .song, .song_swm => 2,
        .pattern => 3,
        .instruments => 4,
        .volfx => 5,
        .visualizer => 6,
    };
}

pub fn draw(c: *TextCanvas, st: *const hud.State, km: *const kb.Keymap) void {
    const bw: usize = @min(c.w -| 4, 70);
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
        if (cur) c.putRepeat(x -| 1, sy, n.len + 2, ' ', theme.cursor_fg, theme.header_bg);
        c.putStr(x, sy, n, if (cur) theme.text_bright else theme.text_dim, if (cur) theme.header_bg else theme.bg);
        x += n.len;
    }
    c.put(x + 1, sy, 0x25B6, theme.accent, theme.bg); // ▶

    // ---- page content
    const lx = x0 + 3;
    const rx = x0 + 38;
    const lw = 33;
    const rw = bw -| 41;
    const top = y0 + 3;
    switch (page) {
        0 => drawGlobal(c, st, km, lx, rx, lw, rw, top),
        1 => drawProject(c, km, lx, lw, top),
        2 => drawSong(c, lx, rx, top),
        3 => drawPattern(c, km, lx, lw, rx, top),
        4 => drawInstruments(c, km, lx, lw, rx, top),
        5 => drawVolfx(c, lx, top),
        else => drawViz(c, lx, top),
    }

    c.putStr(x0 + 3, y0 + bh - 1, " LT/RT page ", theme.text_dim, theme.header_bg);
}

fn sec(c: *TextCanvas, x: usize, y: usize, t: []const u8) void {
    c.putStr(x, y, t, theme.chan_hdr, theme.bg);
}

fn fixed(c: *TextCanvas, x: usize, y: usize, keys: []const u8, what: []const u8) void {
    c.putStr(x, y, keys, theme.accent_hot, theme.bg);
    c.putStr(x + 9, y, what, theme.text, theme.bg);
}

fn drawGlobal(
    c: *TextCanvas,
    st: *const hud.State,
    km: *const kb.Keymap,
    lx: usize,
    rx: usize,
    lw: usize,
    rw: usize,
    top: usize,
) void {
    var y = top;
    sec(c, lx, y, "TRANSPORT");
    y += 1;
    for ([_]kb.Action{
        .play_start, .play_resume, .play_pattern, .stop, .rewind, .jam_all_off,
    }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    sec(c, lx, y, "FILES");
    y += 1;
    for ([_]kb.Action{ .open_file, .open_instrument, .project_save, .project_new }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    kv(c, lx, y, lw, km, .reload_keys);
    y += 1;
    kv(c, lx, y, lw, km, .quit);
    c.putStr(lx + 9, y + 1, "(and ESC: press twice)", theme.text_dim, theme.bg);

    // right column: the SCREEN LIST, drawn as the column it is — you
    // are looking at the same shape your fingers walk (session 20)
    y = top;
    sec(c, rx, y, "SCREENS");
    y += 1;
    kv(c, rx, y, rw, km, .screen_next);
    y += 1;
    kv(c, rx, y, rw, km, .screen_prev);
    y += 1;
    fixed(c, rx, y, "^UP/DN", "up and down this list");
    y += 2;
    drawScreenList(c, st, rx + 2, y);
    y += hud.SCREEN_ROWS.len + 1;
    // UNDO is on the GLOBAL page because it works everywhere — and the
    // header is the whole model: it acts on the target the cursor is
    // on, and never on anything you cannot see (session 23). The old
    // "SPACE = EDIT/JAM" note left with it: the PATTERN page documents
    // that key already, and this column had no room for both.
    sec(c, rx, y, "UNDO (the thing you are on)");
    y += 1;
    for ([_]kb.Action{ .undo, .redo, .undo_list }) |a| {
        kv(c, rx, y, rw, km, a);
        y += 1;
    }
    y += 1;
    sec(c, rx, y, "IN THE FILE DIALOG");
    // putStr is byte-wise ASCII (GOTCHAS): the separator dot is a
    // CODEPOINT put, never a character in the string
    c.putStr(rx, y + 1, "SPACE play", theme.text_dim, theme.bg);
    c.put(rx + 11, y + 1, 0xB7, theme.dots, theme.bg); // ·
    c.putStr(rx + 13, y + 1, "S-UP/DN oct", theme.text_dim, theme.bg);
}

/// The screen list, one rung per line, the screen you are on inverted.
/// The work rung prints BOTH its halves with a bar between them, which
/// is the whole navigation model in one glyph: everything is a step up
/// or down, except those two, which are a TAB apart.
fn drawScreenList(c: *TextCanvas, st: *const hud.State, x: usize, y0: usize) void {
    for (hud.SCREEN_ROWS, 0..) |rung, ry| {
        var cx = x;
        const pair = rung[0] != rung[1];
        for (rung[0 .. if (pair) @as(usize, 2) else 1], 0..) |p, half| {
            if (half > 0) {
                c.put(cx, y0 + ry, 0x2502, theme.sep, theme.bg); // │
                cx += 2;
            }
            const name = hud.pageTitle(p);
            const cur = p == st.page();
            c.putStr(
                cx,
                y0 + ry,
                name,
                if (cur) theme.cursor_fg else theme.text_dim,
                if (cur) theme.playhead_bg else theme.bg,
            );
            cx += name.len + 1;
        }
    }
}

fn drawPattern(c: *TextCanvas, km: *const kb.Keymap, lx: usize, lw: usize, rx: usize, top: usize) void {
    var y = top;
    sec(c, lx, y, "PATTERN");
    y += 1;
    // the left column is 26 characters wide before the right one starts
    fixed(c, lx, y, "ARROWS", "field to field, PGUP/HOME");
    y += 1;
    fixed(c, lx, y, "^LT/RT", "hop N channels: H-HOP");
    y += 2;
    for ([_]kb.Action{ .pattern_next, .pattern_prev, .pattern_length }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    sec(c, lx, y, "VIEW");
    y += 1;
    for ([_]kb.Action{ .grid_cycle, .split_toggle, .col_view, .follow_toggle, .pulse_toggle }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    sec(c, lx, y, "JAM INSTRUMENT");
    y += 1;
    for ([_]kb.Action{ .ins_prev, .ins_next }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }

    // right column: the editor itself
    y = top;
    sec(c, rx, y, "EDIT (the keyboard types)");
    y += 1;
    kv(c, rx, y, 30, km, .jam_toggle);
    y += 1;
    fixed(c, rx, y, "PIANO", "z/q rows enter notes");
    y += 1;
    fixed(c, rx, y, "` 1 .", "note off/cut/clear");
    y += 1;
    fixed(c, rx, y, "digits", "type into the field");
    y += 1;
    fixed(c, rx, y, "LETTERS", "IT fx; hex on SID");
    y += 1;
    c.putStr(rx, y, "in JAM: arrows step channels", theme.text_dim, theme.bg);
    y += 2;
    sec(c, rx, y, "TRANSPOSE (SHIFT+..)");
    y += 1;
    fixed(c, rx, y, "LT/RT", "semitone -/+");
    y += 1;
    fixed(c, rx, y, "UP/DN", "octave +/-");
    y += 1;
    c.putStr(rx, y + 1, "empty note: last note lands", theme.text_dim, theme.bg);
}

fn drawSong(c: *TextCanvas, lx: usize, rx: usize, top: usize) void {
    var y = top;
    sec(c, lx, y, "ORDER LIST");
    y += 1;
    fixed(c, lx, y, "UP/DN", "walk the list");
    y += 1;
    fixed(c, lx, y, "LT/RT", "cross to the CHANNELS");
    y += 1;
    fixed(c, lx, y, "0-9", "type the pattern number");
    y += 1;
    fixed(c, lx, y, "+  -", "the +++ / --- marks");
    y += 1;
    fixed(c, lx, y, "SH+ARR", "count it up/down (1 / 10)");
    y += 1;
    fixed(c, lx, y, "n", "another of THIS pattern");
    y += 1;
    fixed(c, lx, y, "N", "a NEW section: the unused");
    y += 1;
    fixed(c, lx, y, "", "pattern, or a fresh one");
    y += 1;
    fixed(c, lx, y, "DEL", "drop this position");
    y += 1;
    fixed(c, lx, y, "ENTER", "edit that order's pattern");
    y += 1;
    fixed(c, lx, y, "F7", "play the song FROM HERE");
    y += 2;
    c.putStr(lx, y, "the strip is what PLAYS in each", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(lx, y, "pattern: PCM ice, SID amber.", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(lx, y, "a dim PAT number is a repeat.", theme.text_dim, theme.bg);

    y = top;
    sec(c, rx, y, "CHANNELS");
    y += 1;
    fixed(c, rx, y, "0-9", "VOL or PAN, 0-64");
    y += 1;
    fixed(c, rx, y, "L M R", "hard left/centre/right");
    y += 1;
    fixed(c, rx, y, "S", "surround");
    y += 1;
    fixed(c, rx, y, "ENTER", "on MUTE: silence it");
    y += 2;
    c.putStr(rx, y, "the table shows the columns", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(rx, y, "the grid draws - as long as", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(rx, y, "the song is wide, no more.", theme.text_dim, theme.bg);
    y += 2;
    c.putStr(rx, y, "SID pan is the RIG's: it is", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(rx, y, "on the PROJECT page.", theme.text_dim, theme.bg);
    y += 2;
    c.putStr(rx, y, "TAB: the SWM order lists.", theme.text_dim, theme.bg);
}

fn drawInstruments(
    c: *TextCanvas,
    km: *const kb.Keymap,
    lx: usize,
    lw: usize,
    rx: usize,
    top: usize,
) void {
    var y = top;
    sec(c, lx, y, "THE RACK  (letters are the piano)");
    y += 1;
    fixed(c, lx, y, "UP/DOWN", "select I## P## S## W##");
    y += 1;
    fixed(c, lx, y, "ZSXDCV..", "jam it - lower octave");
    y += 1;
    fixed(c, lx, y, "Q2W3ER..", "... upper octave");
    y += 1;
    for ([_]kb.Action{ .octave_down, .octave_up }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    fixed(c, lx, y, "SH+SPACE", "all notes off");
    y += 1;
    fixed(c, lx, y, "^D", "COPY the highlighted");
    y += 1;
    fixed(c, lx, y, "BKSP", "DELETE it (press twice)");
    y += 1;
    fixed(c, lx, y, "END", "the [LOAD] [NEW] row");
    y += 2;
    sec(c, lx, y, "THE SAMPLE EDITOR  (P##)");
    y += 1;
    fixed(c, lx, y, "arrows", "name/tuning/loop/vib");
    y += 1;
    fixed(c, lx, y, "digits", "type; ENTER switches");
    y += 1;
    fixed(c, lx, y, "z", "snap a zero crossing");
    y += 1;
    fixed(c, lx, y, "SH+arrow", "nudge (C5: a semitone)");
    y += 1;
    c.putStr(lx, y, "a sample lives in the .it -", theme.text_dim, theme.bg);
    y += 1;
    c.putStr(lx, y, "the PROJECT save writes it", theme.text_dim, theme.bg);

    // right column: the SID half, then what both editors share
    y = top;
    sec(c, rx, y, "THE SWI EDITOR (S## W##)");
    y += 1;
    fixed(c, rx, y, "arrows", "params, then tables");
    y += 1;
    fixed(c, rx, y, "0-9 A-F", "type hex");
    y += 1;
    fixed(c, rx, y, "ENTER", "toggle / add a row");
    y += 1;
    fixed(c, rx, y, "SH+arrow", "nudge the value");
    y += 1;
    fixed(c, rx, y, "BKSP", "delete the row");
    y += 1;
    fixed(c, rx, y, "g", "gate-off marker");
    y += 1;
    const save = km.labelAll(.project_save);
    fixed(c, rx, y, if (save.len > 0) save else "F10", "write the .swi");
    y += 2;
    sec(c, rx, y, "BOTH EDITORS");
    y += 1;
    fixed(c, rx, y, "RIGHT", "or ENTER: step in");
    y += 1;
    fixed(c, rx, y, "ESC", "hand the rack back");
    y += 1;
    fixed(c, rx, y, "LEFT", "... off the 1st field");
    y += 1;
    fixed(c, rx, y, "SPACE", "test note");
    y += 1;
    fixed(c, rx, y, "[ ]", "its octave");
    y += 1;
    c.putStr(rx, y + 1, "the line under the fields", theme.text_dim, theme.bg);
    c.putStr(rx, y + 2, "reads the value back to you", theme.text_dim, theme.bg);
}

fn drawProject(c: *TextCanvas, km: *const kb.Keymap, lx: usize, lw: usize, top: usize) void {
    var y = top;
    sec(c, lx, y, "THE COCKPIT");
    y += 1;
    fixed(c, lx, y, "ARROWS", "move focus");
    y += 1;
    fixed(c, lx, y, "ENTER", "edit field / run button (ESC reverts text)");
    y += 1;
    fixed(c, lx, y, "digits", "type into SPEED/TEMPO/IT COLS/H-HOP");
    y += 1;
    fixed(c, lx, y, "SHIFT+..", "LT/RT nudge 1  UP/DN nudge 10");
    y += 1;
    c.putStr(lx + 9, y, "the line under the fields says what each one does", theme.text_dim, theme.bg);
    y += 2;
    sec(c, lx, y, "BUTTONS");
    y += 1;
    fixed(c, lx, y, "NEW", "fresh untitled duet (press twice when dirty)");
    y += 1;
    kv(c, lx, y, lw + 20, km, .project_save);
    y += 1;
    c.putStr(lx + 9, y, "(first save opens the name dialog)", theme.text_dim, theme.bg);
}

fn drawVolfx(c: *TextCanvas, lx: usize, top: usize) void {
    c.putStr(lx, top, "VOLUME/FX", theme.chan_hdr, theme.bg);
    c.putStr(lx, top + 2, "v0 placeholder (channel vol/pan table)", theme.text, theme.bg);
    c.putStr(lx, top + 3, "the real screen is being specced", theme.text_dim, theme.bg);
}

fn drawViz(c: *TextCanvas, lx: usize, top: usize) void {
    var y = top;
    sec(c, lx, y, "VISUALIZER");
    y += 1;
    fixed(c, lx, y, "LT/RT", "cycle VU BARS / SPECTRUM / SCOPE / PLASMA");
    y += 1;
    fixed(c, lx, y, "UP/DN", "bar style NORMAL / SCANLINES / GAP");
    y += 1;
    c.putStr(lx + 9, y, "(on VU BARS + SPECTRUM)", theme.text_dim, theme.bg);
    y += 2;
    c.putStr(lx, y, "DUO + COPPER are parked (--viz reaches them)", theme.text_dim, theme.bg);
}

fn kv(c: *TextCanvas, x: usize, y: usize, maxw: usize, km: *const kb.Keymap, a: kb.Action) void {
    var buf: [64]u8 = undefined;
    // ALL bindings, not just the first — F-key and ^-chord
    // alternatives were invisible here (m64's session-12 catch)
    const lab = km.labelAll(a);
    const s = if (lab.len == 0)
        std.fmt.bufPrint(&buf, "(unbound)  {s}", .{kb.describe(a)}) catch return
    else
        std.fmt.bufPrint(&buf, "{s:<7}  {s}", .{ lab, kb.describe(a) }) catch return;
    const clipped = s[0..@min(s.len, maxw)];
    c.putStr(x, y, clipped, if (lab.len == 0) theme.text_dim else theme.text, theme.bg);
    if (lab.len > 0) c.putStr(x, y, lab[0..@min(lab.len, maxw)], theme.accent_hot, theme.bg);
}
