//! Instrument mode (M6a) — unified instrument list (IT + SID-Wizard) on
//! the left, themed detail view on the right. SID instruments show their
//! full SW anatomy: header parameters + the three table programs laid
//! out like SID-Wizard's editor columns, with gate-off pointer markers.
//!
//! Verified headless via `--dump-screen --page ins` (text layer only).

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const itf = @import("../it/format.zig");
const swinst = @import("../sid/swinst.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const Rgb = theme.Rgb;

const LIST_W: usize = 22; // list pane incl. margin
const DETAIL_X: usize = LIST_W + 3;
pub const LIST_TOP: usize = 4; // first list row (below header + pane title)

pub fn listHeight(h: usize) usize {
    // one row less than the pane: the LOAD button owns the bottom row
    return if (h > LIST_TOP + 3) h - LIST_TOP - 3 else 1;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);
    c.putRepeat(0, h - 2, w, '─', theme.sep, theme.bg);

    // ---- left pane: unified list (IT ins, PCM samples, SID) ---------
    const total = st.insCount();
    const it_ins = st.itInsCount();
    const it_smp = st.itSmpCount();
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

        if (idx < it_ins) {
            const m = st.module.?;
            const nm = m.instruments[idx].name;
            const tag = std.fmt.bufPrint(&buf, "I{d:0>2}", .{idx + 1}) catch "I??";
            c.putStr(1, y, tag, if (selected) fg else theme.ins_col, bg);
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        } else if (idx < it_ins + it_smp) {
            const m = st.module.?;
            const si = idx - it_ins;
            const nm = m.samples[si].name;
            const tag = std.fmt.bufPrint(&buf, "P{d:0>2}", .{si + 1}) catch "P??";
            c.putStr(1, y, tag, if (selected) fg else theme.vol_col, bg);
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        } else if (idx < it_ins + it_smp + st.sid_pool.len) {
            const si = idx - it_ins - it_smp;
            const inst = &st.sid_pool[si];
            const tag = std.fmt.bufPrint(&buf, "S{d:0>2}", .{si + 1}) catch "S??";
            c.putStr(1, y, tag, if (selected) fg else theme.sid_hdr, bg);
            const nm = inst.nameTrim();
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        } else {
            // the SWM song's embedded instrument bank
            const wi = idx - it_ins - it_smp - st.sid_pool.len;
            const inst = &st.swm.?.instruments[wi];
            const tag = std.fmt.bufPrint(&buf, "W{d:0>2}", .{wi + 1}) catch "W??";
            c.putStr(1, y, tag, if (selected) fg else theme.sid_hdr, bg);
            const nm = inst.nameTrim();
            c.putStr(5, y, nm[0..@min(nm.len, LIST_W - 6)], fg, bg);
        }
    }
    if (st.ins_scroll > 0) c.put(LIST_W - 1, LIST_TOP, '^', theme.accent_hot, theme.bg);
    if (st.ins_scroll + vis < total) c.put(LIST_W - 1, h - 4, 'v', theme.accent_hot, theme.bg);

    // the CONSTANT load button — the rack's virtual last slot (m64):
    // Down past the last entry lands here, ENTER (or 'i': the piano
    // only claims keys over a real instrument) opens the picker
    widgets.button(c, 1, h - 3, "LOAD INSTRUMENT", st.ins_sel >= total);

    // vertical separator
    var y: usize = 3;
    while (y < h - 2) : (y += 1) c.put(LIST_W + 1, y, '│', theme.sep, theme.bg);

    // ---- right pane: detail -----------------------------------------
    if (st.ins_sel >= total) {
        const lead = if (total == 0) "the rack is empty" else "load more instruments";
        c.putStr(DETAIL_X, 5, lead, theme.text_dim, theme.bg);
        c.putStr(DETAIL_X, 7, ".swi -> SID pool (S##)    .wav -> sample slot (P##)", theme.text, theme.bg);
        c.putStr(DETAIL_X, 9, "ENTER or i opens the picker", theme.text_dim, theme.bg);
    } else if (st.ins_sel < it_ins) {
        drawItDetail(c, st, st.ins_sel);
    } else if (st.ins_sel < it_ins + it_smp) {
        drawSmpDetail(c, st, st.ins_sel - it_ins);
    } else if (st.ins_sel < it_ins + it_smp + st.sid_pool.len) {
        const si = st.ins_sel - it_ins - it_smp;
        const src = if (si < st.sid_files.len) st.sid_files[si] else "";
        drawSwiDetail(c, &st.sid_pool[si], src, w);
    } else {
        const wi = st.ins_sel - it_ins - it_smp - st.sid_pool.len;
        const src = if (st.swm_path) |p| std.fs.path.basename(p) else "(swm)";
        drawSwiDetail(c, &st.swm.?.instruments[wi], src, w);
    }

    // ---- footer ------------------------------------------------------
    c.fillRow(h - 1, theme.text, theme.header_bg);
    var obuf: [96]u8 = undefined;
    const foot = std.fmt.bufPrint(
        &obuf,
        "TAB next page  UP/DN select  Z..M Q2W3.. jam (oct {d})  [ ] octave  RET all-off  ESC quit",
        .{st.jam_octave},
    ) catch "";
    c.putStr(1, h - 1, foot, theme.text, theme.header_bg);
    var tbuf: [24]u8 = undefined;
    const on_it_entry = st.ins_sel < st.sidBase() and st.module != null;
    const tag: []const u8 = if (st.ins_sel >= st.insCount())
        "[load]" // the button slot: keys fall through to the keymap
    else if (on_it_entry)
        "[jam: PCM]"
    else if (st.jam_ready)
        std.fmt.bufPrint(&tbuf, "[jam: SID {s}]", .{st.sid_model_name}) catch "[jam]"
    else
        "[jam off]";
    const tw = hud.drawTimeChip(c, st);
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, h - 1, tag, theme.text_dim, theme.header_bg);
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
    line(c, x, 7, &buf, "GLOBAL-VOL {d}   DEFAULT-PAN {s}   RANDOM vol {d}% pan {d}", .{
        inst.global_vol,
        if (inst.default_pan & 0x80 == 0) "ON" else "--",
        inst.rand_vol,
        inst.rand_pan,
    });
    drawEnvLine(c, x, 9, &buf, "VOL-ENV  ", &inst.vol_env);
    drawEnvLine(c, x, 10, &buf, "PAN-ENV  ", &inst.pan_env);
    drawEnvLine(c, x, 11, &buf, "PITCH-ENV", &inst.pitch_env);

    // note map summary: which samples, over which played-note range
    var used: [100]bool = @splat(false);
    var lo: usize = 120;
    var hi: usize = 0;
    for (inst.note_map, 0..) |e, n| {
        if (e.sample == 0 or e.sample > 99) continue;
        used[e.sample] = true;
        if (n < lo) lo = n;
        if (n > hi) hi = n;
    }
    var list_buf: [40]u8 = undefined;
    var pos: usize = 0;
    var count: usize = 0;
    for (used, 0..) |u, s| {
        if (!u) continue;
        count += 1;
        if (pos + 4 <= list_buf.len) {
            const seg = std.fmt.bufPrint(list_buf[pos..], "{s}{d:0>2}", .{
                if (pos == 0) "" else ",", s,
            }) catch break;
            pos += seg.len;
        }
    }
    if (count > 0) {
        var n0: [3]u8 = undefined;
        var n1: [3]u8 = undefined;
        _ = itf.noteText(@intCast(lo + 1), &n0);
        _ = itf.noteText(@intCast(hi + 1), &n1);
        line(c, x, 13, &buf, "SAMPLE-MAP  P{s}   notes {s}..{s}", .{ list_buf[0..pos], &n0, &n1 });
    } else {
        c.putStr(x, 13, "SAMPLE-MAP  (empty)", theme.text_dim, theme.bg);
    }
    if (inst.filename.len > 0)
        line(c, x, 14, &buf, "FILE {s}", .{inst.filename});
    c.putStr(x, 16, "(the piano rows jam this instrument on background voices)", theme.text_dim, theme.bg);
}

fn drawEnvLine(
    c: *TextCanvas,
    x: usize,
    y: usize,
    buf: []u8,
    label: []const u8,
    env: *const itf.Envelope,
) void {
    if (!env.on) {
        const s = std.fmt.bufPrint(buf, "{s} --", .{label}) catch return;
        c.putStr(x, y, s, theme.text_dim, theme.bg);
        return;
    }
    const s = std.fmt.bufPrint(buf, "{s} ON  {d} nodes{s}{s}{s}", .{
        label,
        env.nodes,
        if (env.sustain) "  sus" else "",
        if (env.loop) "  loop" else "",
        if (env.carry) "  carry" else "",
    }) catch return;
    c.putStr(x, y, s, theme.text, theme.bg);
}

// ------------------------------------------------------------ PCM detail

fn drawSmpDetail(c: *TextCanvas, st: *const hud.State, idx: usize) void {
    var buf: [128]u8 = undefined;
    const m = st.module.?;
    const smp = &m.samples[idx];
    const x = DETAIL_X;

    c.putStr(x, 3, smp.name, theme.text_bright, theme.bg);
    c.putStr(x, 4, "PCM SAMPLE", theme.text_dim, theme.bg);

    const secs = if (smp.c5speed > 0)
        @as(f64, @floatFromInt(smp.length)) / @as(f64, @floatFromInt(smp.c5speed))
    else
        0;
    line(c, x, 6, &buf, "LENGTH {d} frames (~{d:.2}s at C-5)   {s}-BIT {s}", .{
        smp.length,
        secs,
        @as([]const u8, if (smp.flags.bits16) "16" else "8"),
        @as([]const u8, if (smp.channels == 2) "STEREO" else "MONO"),
    });
    line(c, x, 7, &buf, "C5SPEED {d} Hz   VOL {d}   GLOBAL-VOL {d}   DEFAULT-PAN {s}", .{
        smp.c5speed,
        smp.vol,
        smp.global_vol,
        if (smp.default_pan & 0x80 != 0) "ON" else "--",
    });
    if (smp.flags.loop) {
        line(c, x, 9, &buf, "LOOP {d}..{d} {s}", .{
            smp.loop_begin, smp.loop_end,
            @as([]const u8, if (smp.flags.pingpong) "PING-PONG" else "FORWARD"),
        });
    } else {
        c.putStr(x, 9, "LOOP --", theme.text_dim, theme.bg);
    }
    if (smp.flags.sustain) {
        line(c, x, 10, &buf, "SUSTAIN {d}..{d} {s}", .{
            smp.sus_begin, smp.sus_end,
            @as([]const u8, if (smp.flags.pingpong_sus) "PING-PONG" else "FORWARD"),
        });
    } else {
        c.putStr(x, 10, "SUSTAIN --", theme.text_dim, theme.bg);
    }
    if (smp.vib_depth != 0)
        line(c, x, 11, &buf, "AUTO-VIB depth {d} speed {d} sweep {d} type {d}", .{
            smp.vib_depth, smp.vib_speed, smp.vib_rate, smp.vib_type,
        });
    if (smp.filename.len > 0)
        line(c, x, 13, &buf, "FILE {s}", .{smp.filename});

    if (!m.flags.instruments)
        line(c, x, 15, &buf, "(sample mode: ins column {d:0>2} plays this on PCM channels)", .{idx + 1});
}

fn onOff(b: bool) []const u8 {
    return if (b) "ON" else "--";
}

// ------------------------------------------------------------ SWI detail

fn drawSwiDetail(c: *TextCanvas, inst: *const swinst.SwInstrument, src: []const u8, w: usize) void {
    var buf: [128]u8 = undefined;
    const x = DETAIL_X;

    // name + source (a loose .swi file, or the .swm the bank came from)
    c.putStr(x, 3, inst.nameTrim(), theme.text_bright, theme.bg);
    c.putStr(x + 9, 3, "SID-WIZARD INSTRUMENT", theme.text_dim, theme.bg);
    if (src.len > 0 and x + 32 + src.len < w)
        c.putStr(w - src.len - 1, 3, src, theme.text_dim, theme.bg);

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
