//! Project page (v0: display only) — the tracker's own format made
//! visible: metadata + every referenced file with its loaded state.
//! Editing/saving lands with M8; this page is the mental model.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const swmod = @import("../sid/swmod.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

const X: usize = 3;
const VAL_X: usize = 17;

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [160]u8 = undefined;

    hud.drawHeader(c, st);
    c.putRepeat(0, h - 2, w, '─', theme.sep, theme.bg);

    const proj = st.project orelse {
        c.putStr(X, 3, "PROJECT", theme.chan_hdr, theme.bg);
        c.putStr(VAL_X, 3, " none ", theme.cursor_fg, theme.cursor_bg);
        c.putStr(VAL_X + 8, 3, "ENTER opens the project picker (.zon)", theme.text_dim, theme.bg);
        c.putStr(X, 6, "a project is a small .zon text file tying the working files together:", theme.text, theme.bg);
        c.putStr(X, 8, "  .{", theme.text_dim, theme.bg);
        c.putStr(X, 9, "      .name = \"My Song\",", theme.text_dim, theme.bg);
        c.putStr(X, 10, "      .it = \"song.it\",", theme.text_dim, theme.bg);
        c.putStr(X, 11, "      .swi = .{ \"bass.swi\", \"lead.swi\" },   // or: .swm = \"song.swm\"", theme.text_dim, theme.bg);
        c.putStr(X, 12, "      .sid_channels = .{ 4, 5 },", theme.text_dim, theme.bg);
        c.putStr(X, 13, "  }", theme.text_dim, theme.bg);
        c.putStr(X, 15, "run it:  duetracker song.zon", theme.text, theme.bg);
        footer(c);
        return;
    };

    // ---- metadata ----------------------------------------------------
    c.putStr(X, 3, "PROJECT", theme.chan_hdr, theme.bg);
    const name = if (proj.name.len > 0) proj.name else "(unnamed)";
    c.putStr(VAL_X, 3, name, theme.text_bright, theme.bg);
    var y: usize = 4;
    if (proj.author.len > 0) {
        c.putStr(X, y, "AUTHOR", theme.text_dim, theme.bg);
        c.putStr(VAL_X, y, proj.author, theme.text, theme.bg);
        y += 1;
    }
    if (proj.comment.len > 0) {
        c.putStr(X, y, "COMMENT", theme.text_dim, theme.bg);
        c.putStr(VAL_X, y, proj.comment[0..@min(proj.comment.len, w - VAL_X - 1)], theme.text, theme.bg);
        y += 1;
    }
    y += 1;

    // ---- IT half -----------------------------------------------------
    c.putStr(X, y, "IT SONG", theme.ins_col, theme.bg);
    if (proj.it) |path| {
        c.putStr(VAL_X, y, base(path), theme.text_bright, theme.bg);
        y += 1;
        if (st.module) |m| {
            const mode: []const u8 = if (m.flags.instruments) "instrument-mode" else "sample-mode";
            line(c, VAL_X, y, &buf, "\"{s}\"  {s}  spd {d} bpm {d}", .{ m.name, mode, m.speed, m.tempo });
            y += 1;
            line(c, VAL_X, y, &buf, "{d} orders  {d} patterns  {d} instruments  {d} samples", .{
                m.orders.len, m.patterns.len, m.instruments.len, m.samples.len,
            });
            y += 1;
        } else {
            c.putStr(VAL_X, y, "NOT LOADED", theme.accent_hot, theme.bg);
            y += 1;
        }
    } else {
        c.putStr(VAL_X, y, "(none)", theme.text_dim, theme.bg);
        y += 1;
    }
    y += 1;

    // ---- SID half (either/or by design) -----------------------------
    c.putStr(X, y, "SID SOURCE", theme.sid_hdr, theme.bg);
    if (proj.swm) |path| {
        c.putStr(VAL_X, y, base(path), theme.text_bright, theme.bg);
        y += 1;
        if (st.swm) |sm| {
            line(c, VAL_X, y, &buf, "SWM \"{s}\"  {d}x multispeed  driver {d}  {d} subtunes", .{
                swmod.authorTrim(&sm.header), sm.header.fspeed,
                sm.header.driver_type,        sm.subtuneCount(),
            });
            y += 1;
            line(c, VAL_X, y, &buf, "{d} patterns  {d} instruments (W01-W{d:0>2} on the TAB page)", .{
                sm.patterns.len, sm.instruments.len, sm.instruments.len,
            });
            y += 1;
            if (st.module != null) {
                c.putStr(VAL_X, y, "co-playback: SWM rides the IT clock (Txx bends both; 'v' = grid)", theme.text_dim, theme.bg);
                y += 1;
            }
        } else {
            c.putStr(VAL_X, y, "NOT LOADED", theme.accent_hot, theme.bg);
            y += 1;
        }
    } else if (proj.swi.len > 0) {
        line(c, VAL_X, y, &buf, "{d} SID-WIZARD instruments (.swi)", .{proj.swi.len});
        y += 1;
        for (proj.swi, 0..) |path, i| {
            if (y >= h - 4) break;
            line(c, VAL_X, y, &buf, "S{d:0>2}  {s}", .{ i + 1, base(path) });
            y += 1;
        }
    } else {
        c.putStr(VAL_X, y, "(none)", theme.text_dim, theme.bg);
        y += 1;
    }
    y += 1;

    if (proj.sid_channels.len > 0) {
        c.putStr(X, y, "SID CHANNELS", theme.sid_hdr, theme.bg);
        var pos: usize = 0;
        var cbuf: [48]u8 = undefined;
        for (proj.sid_channels, 0..) |ch, i| {
            const seg = std.fmt.bufPrint(cbuf[pos..], "{s}SD{d:0>2}", .{
                if (i == 0) "" else " ", ch,
            }) catch break;
            pos += seg.len;
        }
        c.putStr(VAL_X, y, cbuf[0..pos], theme.text, theme.bg);
        line(c, VAL_X + pos + 2, y, &buf, "(voices 1-{d}, IT is the timing master)", .{proj.sid_channels.len});
        y += 1;
    }
    c.putStr(X, y, "SID MODEL", theme.text_dim, theme.bg);
    c.putStr(VAL_X, y, proj.sid_model orelse "8580 (default)", theme.text, theme.bg);

    footer(c);
}

fn footer(c: *TextCanvas) void {
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, "TAB next page  SPACE play/pause  S stop  ESC quit", theme.text, theme.header_bg);
    const tag = "[project v0: display only — editing lands with the M8 editor]";
    if (tag.len + 1 < c.w) c.putStr(c.w - tag.len - 1, c.h - 1, tag, theme.text_dim, theme.header_bg);
}

fn base(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

fn line(
    c: *TextCanvas,
    x: usize,
    y: usize,
    buf: []u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return;
    c.putStr(x, y, s, theme.text, theme.bg);
}
