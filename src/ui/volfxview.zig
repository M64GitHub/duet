//! Volume & FX screen (the LSDJ map's 'V') — v0 placeholder showing
//! the module's channel volume/pan setup and the global levels. m64
//! specs the real screen with the editor (mixer? filter? live FX?).

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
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

    c.putStr(3, 5, "CH   VOL  PAN        CH   VOL  PAN", theme.chan_hdr, theme.bg);
    const used = m.usedChannels();
    const rows_avail = if (h > 9) h - 9 else 1;
    var i: usize = 0;
    while (i < used and i < rows_avail * 2) : (i += 1) {
        const col = i / rows_avail;
        const y = 6 + (i % rows_avail);
        const x = 3 + col * 21;
        const raw_pan = m.chan_pan[i];
        const muted = raw_pan & 128 != 0;
        const pan7 = raw_pan & 127;
        var pb: [8]u8 = undefined;
        const pan_s = if (pan7 == 100)
            "srnd"
        else
            std.fmt.bufPrint(&pb, "{d:>3}", .{pan7}) catch "?";
        const line = std.fmt.bufPrint(&buf, "{d:0>2}   {d:>3}  {s}{s}", .{
            i + 1, m.chan_vol[i], pan_s, if (muted) "  MUTE" else "",
        }) catch "";
        const sid = st.isSidChan(i);
        c.putStr(x, y, line, if (muted) theme.text_dim else if (sid) theme.sid_hdr else theme.text, theme.bg);
    }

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
