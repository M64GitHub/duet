//! Instrument mode (M6a) — unified instrument list (IT + SID-Wizard) on
//! the left, themed detail view on the right. SID instruments show their
//! full SW anatomy: header parameters + the three table programs laid
//! out like SID-Wizard's editor columns, with gate-off pointer markers.
//!
//! Verified headless via `--dump-screen --page ins` (text layer only).

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const itf = @import("../it/format.zig");
const swinst = @import("../sid/swinst.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const Rgb = theme.Rgb;

const LIST_W: usize = 22; // list pane incl. margin
const DETAIL_X: usize = LIST_W + 3;
pub const LIST_TOP: usize = 4; // first list row (below header + pane title)

pub fn listHeight(h: usize) usize {
    return if (h > LIST_TOP + 2) h - LIST_TOP - 2 else 1;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);
    c.putRepeat(0, h - 2, w, '─', theme.sep, theme.bg);

    // ---- left pane: unified list ------------------------------------
    const total = st.insCount();
    const it_count = st.itInsCount();
    const label = std.fmt.bufPrint(&buf, "INSTRUMENTS {d}", .{total}) catch "INSTRUMENTS";
    c.putStr(1, 3, label, theme.chan_hdr, theme.bg);
    c.putRepeat(1, LIST_TOP - 1, 0, ' ', theme.text, theme.bg);

    const vis = listHeight(h);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = st.ins_scroll + i;
        if (idx >= total) break;
        const y = LIST_TOP + i;
        const selected = idx == st.ins_sel;
        const bg = if (selected)
            (if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink)
        else
            theme.bg;
        const fg = if (selected) theme.cursor_fg else theme.text;
        if (selected) c.putRepeat(1, y, LIST_W - 1, ' ', fg, bg);

        if (idx < it_count) {
            const m = st.module.?;
            const nm = m.instruments[idx].name;
            const tag = std.fmt.bufPrint(&buf, "I{d:0>2}", .{idx + 1}) catch "I??";
            c.putStr(1, y, tag, if (selected) fg else theme.ins_col, bg);
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        } else {
            const si = idx - it_count;
            const inst = &st.sid_pool[si];
            const tag = std.fmt.bufPrint(&buf, "S{d:0>2}", .{si + 1}) catch "S??";
            c.putStr(1, y, tag, if (selected) fg else theme.accent_hot, bg);
            const nm = inst.nameTrim();
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        }
    }
    if (st.ins_scroll > 0) c.put(LIST_W - 1, LIST_TOP, '^', theme.accent_hot, theme.bg);
    if (st.ins_scroll + vis < total) c.put(LIST_W - 1, h - 3, 'v', theme.accent_hot, theme.bg);

    // vertical separator
    var y: usize = 3;
    while (y < h - 2) : (y += 1) c.put(LIST_W + 1, y, '│', theme.sep, theme.bg);

    // ---- right pane: detail -----------------------------------------
    if (total == 0) {
        c.putStr(DETAIL_X, 5, "no instruments loaded", theme.text_dim, theme.bg);
        c.putStr(DETAIL_X, 7, "load .swi files:  sid-movy song.it bass.swi lead.swi", theme.text, theme.bg);
        c.putStr(DETAIL_X, 8, "or a directory :  sid-movy --swi-dir path/to/instruments", theme.text, theme.bg);
    } else if (st.ins_sel < it_count) {
        drawItDetail(c, st, st.ins_sel);
    } else {
        drawSwiDetail(c, st, st.ins_sel - it_count, w);
    }

    // ---- footer ------------------------------------------------------
    c.fillRow(h - 1, theme.text, theme.header_bg);
    var obuf: [96]u8 = undefined;
    const foot = std.fmt.bufPrint(
        &obuf,
        "TAB pattern  UP/DN select  Z..M Q2W3.. jam (oct {d})  [ ] octave  RET all-off  ESC quit",
        .{st.jam_octave},
    ) catch "";
    c.putStr(1, h - 1, foot, theme.text, theme.header_bg);
    const tag: []const u8 = if (st.jam_ready) "[jam: SID 6581]" else "[jam off]";
    if (tag.len + 1 < c.w) c.putStr(c.w - tag.len - 1, h - 1, tag, theme.text_dim, theme.header_bg);
}

// ------------------------------------------------------------- IT detail

fn drawItDetail(c: *TextCanvas, st: *const hud.State, idx: usize) void {
    var buf: [128]u8 = undefined;
    const m = st.module.?;
    const inst = &m.instruments[idx];
    const x = DETAIL_X;

    c.putStr(x, 3, inst.name, theme.text_bright, theme.bg);
    c.putStr(x, 4, "IMPULSE TRACKER INSTRUMENT", theme.text_dim, theme.bg);

    const nna_s = switch (inst.nna) {
        0 => "CUT",
        1 => "CONTINUE",
        2 => "NOTE-OFF",
        else => "FADE",
    };
    line(c, x, 6, &buf, "NNA {s}   DCT {d}  DCA {d}   FADEOUT {d}", .{ nna_s, inst.dct, inst.dca, inst.fadeout });
    line(c, x, 7, &buf, "ENVELOPES  vol {s}  pan {s}  pitch {s}", .{
        onOff(inst.vol_env.on), onOff(inst.pan_env.on), onOff(inst.pitch_env.on),
    });
    if (inst.filename.len > 0)
        line(c, x, 8, &buf, "FILE {s}", .{inst.filename});
    c.putStr(x, 10, "(jam keys play SID instruments; IT jam comes later)", theme.text_dim, theme.bg);
}

fn onOff(b: bool) []const u8 {
    return if (b) "ON" else "--";
}

// ------------------------------------------------------------ SWI detail

fn drawSwiDetail(c: *TextCanvas, st: *const hud.State, si: usize, w: usize) void {
    var buf: [128]u8 = undefined;
    const inst = &st.sid_pool[si];
    const x = DETAIL_X;

    // name + source file
    c.putStr(x, 3, inst.nameTrim(), theme.text_bright, theme.bg);
    c.putStr(x + 9, 3, "SID-WIZARD INSTRUMENT", theme.text_dim, theme.bg);
    if (si < st.sid_files.len) {
        const f = st.sid_files[si];
        if (x + 32 + f.len < w) c.putStr(w - f.len - 1, 3, f, theme.text_dim, theme.bg);
    }

    const ct = inst.ctrl();
    const vib_type: []const u8 = switch (ct.vib_type) {
        0 => "INCREASING",
        1 => "NORMAL",
        2 => "DOWN",
        3 => "UP",
    };
    line(c, x, 5, &buf, "ADSR {X:0>2}/{X:0>2}   HR-ADSR {X:0>2}/{X:0>2}   HR-TIMER {d} {s}", .{
        inst.byte(swinst.OFF_AD),    inst.byte(swinst.OFF_SR),
        inst.byte(swinst.OFF_HR_AD), inst.byte(swinst.OFF_HR_SR),
        ct.hr_timer,                 if (ct.staccato == 1) "STACCATO" else "",
    });
    line(c, x, 6, &buf, "VIBRATO amp {d} rate {d} delay/incr ${X:0>2}  type {s}", .{
        inst.vibAmplitude(), inst.vibRate(), inst.byte(swinst.OFF_VIB_DELAY), vib_type,
    });
    line(c, x, 7, &buf, "ARP-SPEED {d}  CHORD {d:0>2}  OCTAVE {d}  FRAME1-WF ${X:0>2} {s}", .{
        inst.arpSpeed(),           inst.byte(swinst.OFF_DEF_CHORD),
        inst.octaveShift(),        inst.byte(swinst.OFF_FRAME1_WF),
        onOff(ct.frame1_wf == 1),
    });
    line(c, x, 8, &buf, "TABLE-RESET pw {s} flt {s}   MULTISPEED pw {s} flt {s}", .{
        onOff(ct.pw_no_reset == 0),  onOff(ct.flt_no_reset == 0),
        onOff(inst.pwMultispeed()),  onOff(inst.fltMultispeed()),
    });

    // the three table programs, SW-editor style
    const wf_rows = inst.wfTable();
    const pw_rows = inst.pwTable();
    const fl_rows = inst.fltTable();
    const col_w: usize = 19;
    const tx = [3]usize{ x, x + col_w, x + col_w * 2 };
    c.putStr(tx[0], 10, "WF ARP DET", theme.chan_hdr, theme.bg);
    c.putStr(tx[1], 10, "PULSE", theme.chan_hdr, theme.bg);
    c.putStr(tx[2], 10, "FILTER", theme.chan_hdr, theme.bg);

    const go_wf = inst.gateoffRow(swinst.OFF_GATEOFF_WF, swinst.WF_TABLE);
    const go_pw = inst.gateoffRow(swinst.OFF_GATEOFF_PW, inst.byte(swinst.OFF_PW_PTR));
    const go_fl = inst.gateoffRow(swinst.OFF_GATEOFF_FLT, inst.byte(swinst.OFF_FLT_PTR));

    const max_rows = listHeight(c.h) -| 8;
    drawTable(c, tx[0], 11, wf_rows, .wf, go_wf, max_rows, &buf);
    drawTable(c, tx[1], 11, pw_rows, .pulse, go_pw, max_rows, &buf);
    drawTable(c, tx[2], 11, fl_rows, .filter, go_fl, max_rows, &buf);
}

const TableKind = enum { wf, pulse, filter };

fn drawTable(
    c: *TextCanvas,
    x: usize,
    y0: usize,
    rows: []const swinst.SwInstrument.Row,
    kind: TableKind,
    gateoff: ?usize,
    max_rows: usize,
    buf: []u8,
) void {
    var i: usize = 0;
    while (i < rows.len and i < max_rows) : (i += 1) {
        const y = y0 + i;
        const r = rows[i];
        const idx_s = std.fmt.bufPrint(buf[0..4], "{X:0>2}", .{i}) catch "??";
        c.putStr(x, y, idx_s, theme.rownum, theme.bg);

        const cmd_col = cmdColor(kind, r[0]);
        const b0 = std.fmt.bufPrint(buf[4..8], "{X:0>2}", .{r[0]}) catch "??";
        c.putStr(x + 3, y, b0, cmd_col, theme.bg);
        const b1 = std.fmt.bufPrint(buf[8..12], "{X:0>2}", .{r[1]}) catch "??";
        c.putStr(x + 6, y, b1, valColor(kind, r[0], r[1]), theme.bg);
        const b2 = std.fmt.bufPrint(buf[12..16], "{X:0>2}", .{r[2]}) catch "??";
        c.putStr(x + 9, y, b2, theme.fx_col, theme.bg);

        if (gateoff) |g| {
            if (g == i) c.put(x + 12, y, '«', theme.accent_hot, theme.bg);
        }
    }
    if (rows.len > max_rows) {
        const more = std.fmt.bufPrint(buf[0..16], "+{d}", .{rows.len - max_rows}) catch "+?";
        c.putStr(x, y0 + max_rows, more, theme.text_dim, theme.bg);
    }
    if (rows.len == 0) c.putStr(x, y0, "--", theme.dots, theme.bg);
}

fn cmdColor(kind: TableKind, cmd: u8) Rgb {
    return switch (kind) {
        .wf => if (cmd == 0xFE) theme.accent_hot // jump
        else if (cmd <= 0x0F) theme.text_dim // repeat/wait
        else theme.note_col, // waveform
        .pulse, .filter => if (cmd == 0xFE) theme.accent_hot // jump
        else if (cmd >= 0x80) theme.note_col // set
        else theme.vol_col, // sweep
    };
}

fn valColor(kind: TableKind, cmd: u8, val: u8) Rgb {
    if (kind == .wf and cmd != 0xFE) {
        if (val == 0x7F) return theme.accent_hot; // chord call
        if (val == 0x80) return theme.text_dim; // NOP
        if (val >= 0x81 and val <= 0xDF) return theme.ins_col; // absolute
    }
    return theme.text;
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
