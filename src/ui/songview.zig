//! Song screen (the LSDJ map's 'S') — the order list: which pattern
//! plays at which position. Read-only in this milestone; the cursor
//! browses, Enter shows that order's pattern on the pattern screen,
//! and the playhead marker tracks the transport.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = 4; // header (3) + column line

pub fn listHeight(rows: usize) usize {
    return if (rows > TOP + 2) rows - TOP - 2 else 1;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [96]u8 = undefined;

    hud.drawHeader(c, st);

    c.putStr(3, 3, "ORDER  PATTERN", theme.chan_hdr, theme.bg);

    const m = st.module orelse {
        c.putStr(3, 5, "(no IT song loaded)", theme.text_dim, theme.bg);
        if (st.swm != null)
            c.putStr(3, 6, "SWM orderlists live per track - see the pattern grid ('v')", theme.text_dim, theme.bg);
        footer(c, st);
        return;
    };

    const visible = listHeight(h);
    const total = m.orders.len;
    var first: usize = 0;
    if (total > visible and st.sel_order > visible / 2)
        first = @min(st.sel_order - visible / 2, total - visible);

    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const idx = first + i;
        if (idx >= total) break;
        const y = TOP + i;
        const o = m.orders[idx];
        const cur = idx == st.sel_order;
        const on_playhead = st.playing and idx == st.play_order;
        const bg = if (cur)
            (if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink)
        else if (on_playhead)
            theme.playhead_bg
        else
            theme.bg;
        if (cur or on_playhead) c.putRepeat(2, y, 20, ' ', theme.text, bg);

        if (on_playhead) c.put(2, y, '>', theme.accent_hot, bg);
        const line = switch (o) {
            0xFE => std.fmt.bufPrint(&buf, "{d:0>3}    +++", .{idx}) catch "",
            0xFF => std.fmt.bufPrint(&buf, "{d:0>3}    ---", .{idx}) catch "",
            else => std.fmt.bufPrint(&buf, "{d:0>3}    {d:0>2}", .{ idx, o }) catch "",
        };
        const fg = if (cur)
            theme.cursor_fg
        else if (o >= 0xFE)
            theme.text_dim
        else
            theme.text;
        c.putStr(4, y, line, fg, bg);
    }
    if (first > 0) c.put(2, TOP, '^', theme.accent_hot, theme.bg);
    if (first + visible < total) c.put(2, TOP + visible - 1, 'v', theme.accent_hot, theme.bg);

    // side info
    const info_x = 28;
    if (info_x + 30 < w) {
        const info = std.fmt.bufPrint(&buf, "{d} orders  {d} patterns", .{
            m.orders.len, m.patterns.len,
        }) catch "";
        c.putStr(info_x, TOP, info, theme.text_dim, theme.bg);
        c.putStr(info_x, TOP + 2, "ENTER shows the order's pattern", theme.text_dim, theme.bg);
        c.putStr(info_x, TOP + 3, "on the pattern screen", theme.text_dim, theme.bg);
    }
    footer(c, st);
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.putRepeat(0, c.h - 2, c.w, '─', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag = "[song: order list — editing lands with the M8 editor]";
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, c.h - 1, tag, theme.text_dim, theme.header_bg);
}
