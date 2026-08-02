//! Help popup — a rounded-border overlay (neovim-float style) over the
//! current screen, toggled by the help key ('?'). Renders the LIVE
//! keymap, so a reconfigured layout documents itself, plus the LSDJ
//! screen map with the virtual cursor's position highlighted.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const kb = @import("keymap.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub fn draw(c: *TextCanvas, st: *const hud.State, km: *const kb.Keymap) void {
    const bw: usize = @min(c.w -| 4, 70);
    const bh: usize = @min(c.h -| 2, 21);
    if (bw < 40 or bh < 12) return; // terminal too small for the popup
    const x0 = (c.w - bw) / 2;
    const y0 = (c.h - bh) / 2;
    const bord = theme.accent_hot;

    // interior + rounded frame
    var dy: usize = 0;
    while (dy < bh) : (dy += 1)
        c.putRepeat(x0, y0 + dy, bw, ' ', theme.text, theme.bg);
    c.putRepeat(x0 + 1, y0, bw - 2, '─', bord, theme.bg);
    c.putRepeat(x0 + 1, y0 + bh - 1, bw - 2, '─', bord, theme.bg);
    dy = 1;
    while (dy < bh - 1) : (dy += 1) {
        c.put(x0, y0 + dy, '│', bord, theme.bg);
        c.put(x0 + bw - 1, y0 + dy, '│', bord, theme.bg);
    }
    c.put(x0, y0, '╭', bord, theme.bg);
    c.put(x0 + bw - 1, y0, '╮', bord, theme.bg);
    c.put(x0, y0 + bh - 1, '╰', bord, theme.bg);
    c.put(x0 + bw - 1, y0 + bh - 1, '╯', bord, theme.bg);

    var buf: [80]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, " KEYS: {s} ", .{km.name()}) catch " KEYS ";
    c.putStr(x0 + 3, y0, title, theme.text_bright, theme.header_bg);
    const close_lab = std.fmt.bufPrint(&buf, " {s} or ESC closes ", .{km.label(.help)}) catch "";
    if (close_lab.len + 4 < bw)
        c.putStr(x0 + bw - close_lab.len - 3, y0 + bh - 1, close_lab, theme.text_dim, theme.header_bg);

    // ---- left column: transport + view actions
    const lx = x0 + 3;
    const lw = 36; // column width (right column starts past it)
    var y = y0 + 2;
    c.putStr(lx, y, "TRANSPORT", theme.chan_hdr, theme.bg);
    y += 1;
    for ([_]kb.Action{ .play_start, .play_resume, .play_pattern, .stop, .rewind }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }
    y += 1;
    c.putStr(lx, y, "VIEW", theme.chan_hdr, theme.bg);
    y += 1;
    for ([_]kb.Action{ .grid_cycle, .follow_toggle, .pulse_toggle, .pattern_next, .pattern_prev, .reload_keys, .quit }) |a| {
        kv(c, lx, y, lw, km, a);
        y += 1;
    }

    // ---- right column: screens, the map, jam
    const rx = x0 + 41;
    const rw = bw - 44; // stay inside the right border
    y = y0 + 2;
    c.putStr(rx, y, "SCREENS", theme.chan_hdr, theme.bg);
    y += 1;
    kv(c, rx, y, rw, km, .screen_next);
    y += 1;
    c.putStr(rx, y, "^ARROWS  move on map", theme.text, theme.bg);
    y += 2;

    // the LSDJ map, current cell highlighted
    const letters = [4][3]u8{
        .{ 'P', 'P', 'P' },
        .{ 'S', 'p', 'I' },
        .{ 'V', 'V', 'V' },
        .{ 'Z', 'Z', 'Z' },
    };
    for (letters, 0..) |row, my| {
        for (row, 0..) |ch, mx| {
            const cur = mx == st.map_x and my == st.map_y;
            c.put(
                rx + 4 + mx * 2,
                y + my,
                ch,
                if (cur) theme.cursor_fg else theme.text_dim,
                if (cur) theme.playhead_bg else theme.bg,
            );
        }
    }
    c.putStr(rx + 12, y, hud.pageTitle(st.page()), theme.sid_hdr, theme.bg);
    y += 5;

    c.putStr(rx, y, "JAM (instruments)", theme.chan_hdr, theme.bg);
    y += 1;
    c.putStr(rx, y, "Z../Q.. rows  piano", theme.text, theme.bg);
    y += 1;
    kv(c, rx, y, rw, km, .octave_down);
    y += 1;
    kv(c, rx, y, rw, km, .octave_up);
    y += 1;
    kv(c, rx, y, rw, km, .jam_all_off);

    // ---- fixed keys note
    c.putStr(
        lx,
        y0 + bh - 2,
        "fixed: ARROWS/PGUP/PGDN/HOME/END move  ESC quits  SPACE free",
        theme.text_dim,
        theme.bg,
    );
}

fn kv(c: *TextCanvas, x: usize, y: usize, maxw: usize, km: *const kb.Keymap, a: kb.Action) void {
    var buf: [64]u8 = undefined;
    const lab = km.label(a);
    const s = if (lab.len == 0)
        std.fmt.bufPrint(&buf, "(unbound)  {s}", .{kb.describe(a)}) catch return
    else
        std.fmt.bufPrint(&buf, "{s:<7}  {s}", .{ lab, kb.describe(a) }) catch return;
    const clipped = s[0..@min(s.len, maxw)];
    c.putStr(x, y, clipped, if (lab.len == 0) theme.text_dim else theme.text, theme.bg);
    if (lab.len > 0) c.putStr(x, y, lab[0..@min(lab.len, maxw)], theme.accent_hot, theme.bg);
}
