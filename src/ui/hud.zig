//! HUD — header/info bar, pattern grid, footer, and the pixel/glow backdrop.
//!
//! M0 note: the pattern content is deterministic MOCK data (the loader lands
//! in M1); everything else — layout, scrolling, cursor, blink, theme — is the
//! real thing and stays.

const std = @import("std");
const movy = @import("movy");
const theme = @import("theme.zig");
const itf = @import("../it/format.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const Rgb = theme.Rgb;

pub const State = struct {
    module: ?*const itf.Module = null,
    module_path: ?[]const u8 = null,
    pattern_idx: usize = 0,
    n_patterns: usize = 4, // mock
    n_rows: usize = 64,
    n_chans: usize = 4,
    cursor_row: usize = 0,
    cursor_chan: usize = 0,
    blink_on: bool = true,
    kitty: bool = false,
    audio_rate: u32 = 0,
    tone_on: bool = false,
    frame_no: u64 = 0,
};

pub const PATTERN_TOP: usize = 3; // title, song line, separator
pub const CHAN_W: usize = 15; // "C-5 01 v64 A08" + 1 gap

pub fn channelsThatFit(cols: usize) usize {
    if (cols < 5 + CHAN_W) return 1;
    return @max(1, @min(8, (cols - 5) / CHAN_W));
}

pub fn patternHeight(rows: usize) usize {
    return if (rows > PATTERN_TOP + 2) rows - PATTERN_TOP - 2 else 1;
}

pub fn firstVisibleRow(st: *const State, visible: usize) usize {
    if (st.n_rows <= visible) return 0;
    const half = visible / 2;
    if (st.cursor_row <= half) return 0;
    return @min(st.cursor_row - half, st.n_rows - visible);
}

// ------------------------------------------------------------------- text

pub fn drawText(c: *TextCanvas, st: *const State) void {
    const w = c.w;
    const h = c.h;
    var buf: [160]u8 = undefined;
    var abuf: [24]u8 = undefined;

    // title bar
    c.fillRow(0, theme.text, theme.header_bg);
    c.putStr(1, 0, "SID-MOVY 0.1", theme.text_bright, theme.header_bg);
    c.putStr(14, 0, ":: IMPULSE//SID TERMINAL TRACKER", theme.text_dim, theme.header_bg);
    const audio_s = if (st.audio_rate > 0)
        (std.fmt.bufPrint(&abuf, "{d}Hz", .{st.audio_rate}) catch "ERR")
    else
        "OFF";
    const status = std.fmt.bufPrint(&buf, "KITTY {s}  AUDIO {s}  TONE {s}", .{
        if (st.kitty) "ON" else "OFF",
        audio_s,
        if (st.tone_on) "ON" else "--",
    }) catch "";
    if (status.len + 1 < w) c.putStr(w - status.len - 1, 0, status, theme.text, theme.header_bg);

    // song line
    c.fillRow(1, theme.text, theme.header_bg);
    c.putStr(1, 1, "SONG", theme.text_dim, theme.header_bg);
    if (st.module) |m| {
        const name = if (m.name.len > 0) m.name else if (st.module_path) |p|
            std.fs.path.basename(p)
        else
            "(unnamed)";
        c.putStr(6, 1, name, theme.text_bright, theme.header_bg);
        const pinfo = std.fmt.bufPrint(
            &buf,
            "ORD {d}  INS {d}  SMP {d}  PAT {d:0>2}/{d:0>2}  SPD {d}  BPM {d}",
            .{
                m.orders.len,     m.instruments.len, m.samples.len,
                st.pattern_idx,   st.n_patterns,     m.speed,
                m.tempo,
            },
        ) catch "";
        if (pinfo.len + 1 < w) c.putStr(w - pinfo.len - 1, 1, pinfo, theme.text, theme.header_bg);
    } else {
        c.putStr(6, 1, "<none - pass a .it file>", theme.text_bright, theme.header_bg);
        const pinfo = std.fmt.bufPrint(&buf, "ORD --/--  PAT {d:0>2}/{d:0>2}  SPD 06  BPM 125", .{
            st.pattern_idx,
            st.n_patterns,
        }) catch "";
        if (pinfo.len + 1 < w) c.putStr(w - pinfo.len - 1, 1, pinfo, theme.text, theme.header_bg);
    }

    // separators
    c.putRepeat(0, 2, w, '─', theme.sep, theme.bg);
    c.putRepeat(0, h - 2, w, '─', theme.sep, theme.bg);

    // pattern area
    const visible = patternHeight(h);
    const first = firstVisibleRow(st, visible);
    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const row = first + i;
        if (row >= st.n_rows) break;
        drawPatternRow(c, st, PATTERN_TOP + i, row);
    }

    // footer
    c.fillRow(h - 1, theme.text, theme.header_bg);
    c.putStr(1, h - 1, "Q quit   T tone   ARROWS move   +/- pattern", theme.text, theme.header_bg);
    const tag: []const u8 = if (st.module != null)
        "[M1 loader - playback lands in M2]"
    else
        "[no module - mock pattern data]";
    if (tag.len + 1 < w) c.putStr(w - tag.len - 1, h - 1, tag, theme.text_dim, theme.header_bg);
}

fn drawPatternRow(c: *TextCanvas, st: *const State, y: usize, row: usize) void {
    var buf: [4]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "{X:0>2}", .{row}) catch "??";
    const is_cursor_row = row == st.cursor_row;
    const lcol = if (is_cursor_row)
        theme.text_bright
    else if (row % 4 == 0)
        theme.rownum_beat
    else
        theme.rownum;
    c.putStr(1, y, label, lcol, theme.bg);

    var chan: usize = 0;
    while (chan < st.n_chans) : (chan += 1) {
        drawCell(c, st, 4 + chan * CHAN_W, y, row, chan);
    }
}

fn drawCell(c: *TextCanvas, st: *const State, x: usize, y: usize, row: usize, chan: usize) void {
    const cur = row == st.cursor_row and chan == st.cursor_chan;
    const bg_cur = if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink;

    if (st.module) |m| {
        const bg = if (cur) bg_cur else theme.bg;
        if (cur) c.putRepeat(x, y, CHAN_W - 1, ' ', theme.cursor_fg, bg);
        if (st.pattern_idx < m.patterns.len) {
            const pat = &m.patterns[st.pattern_idx];
            if (row < pat.rows and chan < itf.MAX_CHANNELS) {
                const cell = pat.at(row, chan);
                var nb: [3]u8 = undefined;
                var vb: [3]u8 = undefined;
                var fb: [3]u8 = undefined;
                var ib: [2]u8 = undefined;
                const note: []const u8 =
                    if (cell.note != 0) itf.noteText(cell.note, &nb) else "";
                var ins: []const u8 = "";
                if (cell.ins != 0) {
                    const v = @min(cell.ins, 99);
                    ib[0] = '0' + v / 10;
                    ib[1] = '0' + v % 10;
                    ins = &ib;
                }
                const vol: []const u8 = if (cell.volcmd != .none)
                    itf.volText(cell.volcmd, cell.volparam, &vb)
                else
                    "";
                const fx: []const u8 =
                    if (cell.fx != 0) itf.fxText(cell.fx, cell.fxparam, &fb) else "";
                drawPiece(c, x, y, note, 3, if (cur) theme.cursor_fg else theme.note_col, bg, cur);
                drawPiece(c, x + 4, y, ins, 2, if (cur) theme.cursor_fg else theme.ins_col, bg, cur);
                drawPiece(c, x + 7, y, vol, 3, if (cur) theme.cursor_fg else theme.vol_col, bg, cur);
                drawPiece(c, x + 11, y, fx, 3, if (cur) theme.cursor_fg else theme.fx_col, bg, cur);
                return;
            }
        }
        // out of pattern range: blank dots
        drawPiece(c, x, y, "", 3, theme.dots, bg, cur);
        drawPiece(c, x + 4, y, "", 2, theme.dots, bg, cur);
        drawPiece(c, x + 7, y, "", 3, theme.dots, bg, cur);
        drawPiece(c, x + 11, y, "", 3, theme.dots, bg, cur);
        return;
    }

    const r = row + st.pattern_idx * 2; // pattern number visibly changes content

    var note: []const u8 = "";
    var ins: []const u8 = "";
    var vol: []const u8 = "";
    var fx: []const u8 = "";
    switch (chan) {
        0 => if (r % 4 == 0) {
            note = "C-2";
            ins = "01";
            vol = "v64";
        },
        1 => if (r % 8 == 6) {
            note = "A#3";
            ins = "02";
            vol = "v52";
        },
        2 => if (r % 8 == 2) {
            note = "F-4";
            ins = "03";
            vol = "v40";
            fx = "J03";
        },
        3 => if (r % 16 == 12) {
            note = "G-5";
            ins = "04";
            fx = "SD2";
        },
        else => if ((r + chan * 3) % 16 == 0) {
            note = "C-5";
            ins = "05";
            vol = "v32";
        },
    }

    const bg = if (cur) bg_cur else theme.bg;
    if (cur) c.putRepeat(x, y, CHAN_W - 1, ' ', theme.cursor_fg, bg);

    drawPiece(c, x, y, note, 3, if (cur) theme.cursor_fg else theme.note_col, bg, cur);
    drawPiece(c, x + 4, y, ins, 2, if (cur) theme.cursor_fg else theme.ins_col, bg, cur);
    drawPiece(c, x + 7, y, vol, 3, if (cur) theme.cursor_fg else theme.vol_col, bg, cur);
    drawPiece(c, x + 11, y, fx, 3, if (cur) theme.cursor_fg else theme.fx_col, bg, cur);
}

fn drawPiece(c: *TextCanvas, x: usize, y: usize, s: []const u8, width: usize, fg: Rgb, bg: Rgb, cur: bool) void {
    if (s.len > 0) {
        c.putStr(x, y, s, fg, bg);
    } else {
        c.putRepeat(x, y, width, '·', if (cur) fg else theme.dots, bg);
    }
}

// ----------------------------------------------------------------- pixels

pub fn drawPixels(f: *movy.Frame, st: *const State) void {
    const fw = f.w;
    const fh = f.h;

    // background gradient — byte-identical between frames, so the dirty-row
    // encoder never re-sends it
    var y: i32 = 0;
    while (y < fh) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        f.hline(0, y, fw, theme.BG_TOP.lerp(theme.BG_BOT, ny));
    }

    // breathing glow strip under the header separator (text line 2 -> px 5)
    const t = @as(f32, @floatFromInt(st.frame_no)) / 60.0;
    const breathe = 0.045 + 0.02 * @sin(t * 1.6);
    f.ghline(0, 5, fw, theme.GLOW_STRIP.scale(breathe));

    // faint footer strip
    f.ghline(0, fh - 4, fw, theme.GLOW_STRIP.scale(0.03));

    // soft glow behind the cursor row — persists a moment, so moving the
    // cursor leaves a subtle trail (the glow buffer working for us)
    const rows: usize = @intCast(@divTrunc(fh, 2));
    const visible = patternHeight(rows);
    const first = firstVisibleRow(st, visible);
    if (st.cursor_row >= first and st.cursor_row < first + visible) {
        const line = PATTERN_TOP + (st.cursor_row - first);
        const py: i32 = @intCast(line * 2 + 1);
        const cw: i32 = @intCast(@min(4 + st.n_chans * CHAN_W, @as(usize, @intCast(fw))));
        f.ghline(0, py, cw, theme.CURSOR_GLOW.scale(0.10));
    }

    // ambient motes over the pattern area
    var i: i32 = 0;
    while (i < 40) : (i += 1) {
        const mx = @mod(i * 37, fw);
        const my = 8 + @mod(i * 53, @max(fh - 14, 1));
        f.gpx(mx, my, theme.MOTE.scale(0.05));
    }
}
