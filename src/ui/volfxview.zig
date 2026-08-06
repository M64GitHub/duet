//! Volume & FX screen (the LSDJ map's 'V') — v0 placeholder, now down
//! to the GLOBAL levels: per-channel volume/pan/mute moved to the SONG
//! screen in session 24, where they are editable and live against the
//! transport. What is left here is the module-wide trio and a pointer,
//! so the screen is genuinely EMPTY for the real spec (mixer? filter?
//! live FX?) rather than holding a read-only copy of another page.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const itf = @import("../it/format.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const h = c.h;
    var buf: [96]u8 = undefined;

    hud.drawHeader(c, st);

    const m = st.module orelse {
        c.putStr(3, 4, "(no IT song loaded)", theme.text_dim, theme.bg);
        footer(c, st);
        return;
    };

    const g = std.fmt.bufPrint(&buf, "GLOBAL VOL {d:>3}   MIX VOL {d:>3}   PAN SEP {d:>3}", .{
        m.global_vol, m.mix_vol, m.pan_sep,
    }) catch "";
    c.putStr(3, 3, g, theme.text, theme.bg);

    // a count, not a table: the table itself is the SONG screen's, and
    // two screens showing the same numbers is one screen too many
    var muted: usize = 0;
    var i: usize = 0;
    while (i < itf.MAX_CHANNELS) : (i += 1) {
        if (m.chan_pan[i] & 128 != 0) muted += 1;
    }
    const s = std.fmt.bufPrint(&buf, "per-channel VOL / PAN / MUTE live on the SONG screen " ++
        "({d} column{s}, {d} muted)", .{
        st.rig.it_channels,
        @as([]const u8, if (st.rig.it_channels == 1) "" else "s"),
        muted,
    }) catch "";
    c.putStr(3, 5, s, theme.text_dim, theme.bg);

    c.putStr(3, h - 4, "v0 placeholder - the real VOLUME/FX screen is yours to spec", theme.text_dim, theme.bg);
    footer(c, st);
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.putRepeat(0, c.h - 2, c.w, '─', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag = "[volume/fx: v0 placeholder]";
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, c.h - 1, tag, theme.text_dim, theme.header_bg);
}
