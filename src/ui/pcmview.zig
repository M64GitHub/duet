//! THE SAMPLE SURGERY's popup face (M40): the working wave, the op
//! list, the four op buttons and the fade knobs. The exportview layer
//! law verbatim: the text layer carries every number and state
//! (--dump-screen reads the whole popup, plus a block-glyph sparkline
//! twin of the wave), the pixel layer carries THE WAVE — its zone
//! punched TRANSPARENT (ch 0) after widgets.frame clears it opaque.
//! The wave speaks the sample editor's language (waveRamp ink, rim
//! glow) and adds what the surgery needs on top: the loop and sustain
//! windows washed in and marked, because CROP TO LOOP is about to eat
//! everything outside them.

const std = @import("std");
const movy = @import("movy");
const canvas_mod = @import("canvas.zig");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const pcmedit = @import("pcmedit.zig");
const hud = @import("hud.zig");

pub const W: usize = 56;
pub const H: usize = 17;
const PAD: usize = 2;
/// the pixel wave zone: three text rows = six pixels tall
const WAVE_ROW: usize = 2;
const WAVE_ROWS: usize = 3;
const ENV_W = pcmedit.ENV_W;
/// how many op-list lines fit (the newest ones win the window)
const OPS_SHOWN: usize = 3;

pub const Origin = struct { x: usize, y: usize, ok: bool };

pub fn origin(cols: usize, rows: usize) Origin {
    if (cols < W + 2 or rows < H + 2) return .{ .x = 0, .y = 0, .ok = false };
    return .{ .x = (cols - W) / 2, .y = (rows - H) / 2, .ok = true };
}

fn label(c: *canvas_mod.TextCanvas, x: usize, y: usize, s: []const u8) void {
    c.putStr(x, y, s, theme.text_dim, theme.bg);
}

/// A variable-width line (hint, receipt, a long name) must never run
/// through the popup's own border — putStr does not clip.
fn putClipped(c: *canvas_mod.TextCanvas, x: usize, y: usize, s: []const u8, fg: theme.Rgb, max: usize) void {
    c.putStr(x, y, s[0..@min(s.len, max)], fg, theme.bg);
}

pub fn draw(c: *canvas_mod.TextCanvas, st: *const hud.State) void {
    const o = origin(c.w, c.h);
    if (!o.ok) return;
    const ps = &st.pcm;
    const focus: pcmedit.Wid = @enumFromInt(ps.form.focused().id);
    var buf: [72]u8 = undefined;
    widgets.frame(c, o.x, o.y, W, H, "EDIT SAMPLE");

    // the scope line: which slot, which name — and the play hint
    const nm = ps.nameSlice();
    const line = (if (nm.len > 0)
        std.fmt.bufPrint(&buf, "P{X:0>2} \"{s}\"", .{ ps.slot, nm })
    else
        std.fmt.bufPrint(&buf, "P{X:0>2}", .{ps.slot})) catch "P??";
    putClipped(c, o.x + PAD, o.y + 1, line, theme.text_bright, W - 2 * PAD - 15);
    // the mode wears the footer's own pink badge (s102): ON says so
    // loudly and names the octave the keys play in; OFF teaches the key
    if (ps.jam) {
        const b = std.fmt.bufPrint(&buf, " JAM O{d} ", .{st.jam_octave}) catch " JAM ";
        c.putStr(o.x + W - PAD - b.len, o.y + 1, b, theme.bg, theme.accent_pink);
    } else {
        const sp = "SPACE = JAM";
        c.putStr(o.x + W - PAD - sp.len, o.y + 1, sp, theme.text_dim, theme.bg);
    }

    // punch the wave zone transparent so the pixel layer shows through
    var r: usize = 0;
    while (r < WAVE_ROWS) : (r += 1)
        c.putRepeat(o.x + PAD, o.y + WAVE_ROW + r, ENV_W, 0, theme.text, theme.bg);

    // the sparkline twin — the wave a --dump-screen can read
    for (0..ENV_W) |i| {
        const amp: u32 = @max(
            @as(u32, @abs(@as(i32, ps.wave_hi[i]))),
            @as(u32, @abs(@as(i32, ps.wave_lo[i]))),
        );
        if (amp == 0) {
            c.put(o.x + PAD + i, o.y + WAVE_ROW + WAVE_ROWS, '.', theme.text_dim, theme.bg);
        } else {
            const step: u21 = @intCast(0x2581 + @as(u32, @min(amp * 8 / 128, 7)));
            c.put(o.x + PAD + i, o.y + WAVE_ROW + WAVE_ROWS, step, theme.text, theme.bg);
        }
    }

    // the numbers row: length at the sample's own rate, peak, width
    const sc = &ps.sc;
    const c5 = @max(sc.c5speed, 1);
    const secs = sc.length / c5;
    const ms = (@as(u64, sc.length) % c5) * 1000 / c5;
    const pk_db: f32 = if (ps.peak > 0) 20.0 * std.math.log10(ps.peak) else -120.0;
    const nline = std.fmt.bufPrint(&buf, "LEN {d}:{d:0>2}.{d:0>3}   {d} Hz   PEAK {d:.1} dB   {s}", .{
        secs / 60,      secs % 60, ms, sc.c5speed, pk_db,
        @as([]const u8, if (sc.channels == 2) "STEREO" else "MONO"),
    }) catch "";
    putClipped(c, o.x + PAD, o.y + WAVE_ROW + WAVE_ROWS + 1, nline, theme.text, W - 2 * PAD);

    // the op list — the additive history, newest last, ^Z's target
    drawOps(c, ps, o);

    // the op buttons
    widgets.button(c, o.x + PAD, o.y + 11, "CROP TO LOOP", focus == .crop);
    widgets.button(c, o.x + PAD + 17, o.y + 11, "REVERSE", focus == .reverse);
    widgets.button(c, o.x + PAD + 29, o.y + 11, "NORMALIZE", focus == .normalize);

    // the fade row: time, shape, the two directions
    label(c, o.x + PAD, o.y + 12, "FADE");
    const entry = ps.form.numEntry();
    const ms_txt = if (ps.form.focused().id == @intFromEnum(pcmedit.Wid.fade_ms) and entry.len > 0)
        entry
    else
        std.fmt.bufPrint(&buf, "{d}", .{ps.fade_ms}) catch "?";
    widgets.valueChip(c, o.x + PAD + 5, o.y + 12, 5, ms_txt, focus == .fade_ms, false);
    c.putStr(o.x + PAD + 11, o.y + 12, "ms", theme.text, theme.bg);
    widgets.button(c, o.x + PAD + 14, o.y + 12, ps.fade_shape.label(), focus == .fade_shape);
    widgets.button(c, o.x + PAD + 22, o.y + 12, "FADE IN", focus == .fade_in);
    widgets.button(c, o.x + PAD + 34, o.y + 12, "FADE OUT", focus == .fade_out);

    // the inline receipt / refusal line (a save receipt reads green)
    if (ps.msg_len > 0) {
        const msg = ps.message();
        const col = if (msg.len > 0 and msg[0] == 'P') theme.solo_green else theme.text;
        putClipped(c, o.x + PAD, o.y + 13, msg, col, W - 2 * PAD);
    }

    // the hint line teaches the focused field — unless the discard
    // confirm is ARMED, which outranks everything (the export rule)
    const frame32: u32 = @truncate(st.frame_no);
    var hbuf: [56]u8 = undefined;
    var hint: []const u8 = undefined;
    var hint_col = theme.text_dim;
    if (ps.escArmed(frame32)) {
        hint = std.fmt.bufPrint(&hbuf, "ESC AGAIN DISCARDS {d} EDIT{s} - SAVE keeps them", .{
            ps.ops_len, @as([]const u8, if (ps.ops_len == 1) "" else "S"),
        }) catch "ESC AGAIN DISCARDS THE EDITS";
        hint_col = theme.mute_red;
    } else {
        hint = fieldHint(ps, focus, &hbuf);
    }
    putClipped(c, o.x + PAD, o.y + H - 3, hint, hint_col, W - 2 * PAD);

    widgets.button(c, o.x + PAD, o.y + H - 2, "SAVE", focus == .save);
    widgets.button(c, o.x + PAD + 9, o.y + H - 2, "CLOSE", focus == .close);
    label(c, o.x + PAD + 20, o.y + H - 2, "JAM");
    widgets.button(c, o.x + PAD + 24, o.y + H - 2, if (ps.jam) "ON" else "OFF", focus == .jam);
}

/// The op list: a labelled window over the newest OPS_SHOWN entries.
fn drawOps(c: *canvas_mod.TextCanvas, ps: *const pcmedit.State, o: Origin) void {
    var buf: [48]u8 = undefined;
    if (ps.ops_len == 0) {
        label(c, o.x + PAD, o.y + 7, "EDITS   none yet - the buttons below edit a COPY");
        return;
    }
    const head = std.fmt.bufPrint(&buf, "EDITS {d}", .{ps.ops_len}) catch "EDITS";
    c.putStr(o.x + PAD, o.y + 7, head, theme.section_hdr, theme.bg);
    const tb = "^Z takes the last back";
    c.putStr(o.x + W - PAD - tb.len, o.y + 7, tb, theme.text_dim, theme.bg);
    // the newest OPS_SHOWN win the window; the count above says the rest
    const first = ps.ops_len -| OPS_SHOWN;
    for (first..ps.ops_len) |i| {
        const y = o.y + 8 + (i - first);
        const ln = std.fmt.bufPrint(&buf, "{d:0>2} {s}", .{ i + 1, ps.opLabel(i) }) catch "";
        const newest = i + 1 == ps.ops_len;
        putClipped(c, o.x + PAD + 1, y, ln, if (newest) theme.text_bright else theme.text, W - 2 * PAD - 1);
    }
}

fn fieldHint(ps: *const pcmedit.State, focus: pcmedit.Wid, buf: []u8) []const u8 {
    const sc = &ps.sc;
    return switch (focus) {
        .crop => if (sc.loop and sc.loop_end > sc.loop_begin and sc.loop_end <= sc.length)
            std.fmt.bufPrint(buf, "ENTER keeps {d}..{d} - the loop becomes the whole sample", .{
                sc.loop_begin, sc.loop_end,
            }) catch "ENTER keeps the loop window only"
        else
            "no loop armed - the sample editor's LOOP row marks the window",
        .reverse => "ENTER turns the PCM around - the loop windows mirror with it",
        .normalize => blk: {
            if (ps.peak <= 0) break :blk "the sample is silence - nothing to raise";
            const db = -20.0 * std.math.log10(ps.peak);
            if (db < 0.05) break :blk "already at full scale";
            break :blk std.fmt.bufPrint(buf, "ENTER raises the peak {d:.1} dB to full scale, one factor", .{db}) catch "ENTER raises the peak to full scale";
        },
        .fade_ms => "digits type the time in ms - SH+arrows step 10/100",
        .fade_shape => "SH+arrows: LIN is a straight ramp, COS eases like the export tail",
        .fade_in => std.fmt.bufPrint(buf, "ENTER: the first {d} ms rise from exact silence", .{ps.fade_ms}) catch "ENTER fades the head in",
        .fade_out => std.fmt.bufPrint(buf, "ENTER: the last {d} ms land on exact silence", .{ps.fade_ms}) catch "ENTER fades the tail out",
        .save => if (ps.ops_len == 0)
            "nothing changed yet - the ops above edit the copy first"
        else
            std.fmt.bufPrint(buf, "ENTER writes the edit into P{X:0>2} - ^Z after closing restores", .{ps.slot}) catch "ENTER writes the edit into the slot",
        .close => if (ps.ops_len == 0)
            "ESC closes too - the slot was never touched"
        else
            "ESC/ENTER twice discards the edits - SAVE keeps them",
        .jam => if (ps.jam)
            "the piano plays the EDIT at pitch - [ ] octave, SPACE off"
        else
            "SPACE/ENTER: the piano keys play the edit while JAM is on",
    };
}

/// The pixel layer: THE WAVE of the working state in the sample
/// editor's language — plus the loop/sustain washes and markers, which
/// the surgery needs in sight because CROP TO LOOP eats everything
/// outside them.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (!st.pcm_popup) return;
    const ps = &st.pcm;
    const cols: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const o = origin(cols, rows);
    if (!o.ok) return;

    const x0: i32 = @intCast(o.x + PAD);
    const top: i32 = @intCast((o.y + WAVE_ROW) * 2);
    const hpx: i32 = @intCast(WAVE_ROWS * 2);
    f.rect(x0 - 1, top, @intCast(ENV_W + 2), hpx, theme.WAVE_SLOT);

    const sc = &ps.sc;
    // the windows first, washed BEHIND the wave (insview's shadeSpan)
    if (sc.loop and sc.loop_end > sc.loop_begin)
        washSpan(f, x0, top, hpx, sc, sc.loop_begin, sc.loop_end, theme.WAVE_LOOP_BG);
    if (sc.sustain and sc.sus_end > sc.sus_begin)
        washSpan(f, x0, top, hpx, sc, sc.sus_begin, sc.sus_end, theme.WAVE_SUS_BG);

    const mid = top + @divTrunc(hpx, 2);
    f.hline(x0, mid, @intCast(ENV_W), theme.WAVE_BASE);
    const half: f32 = @floatFromInt(@max(@divTrunc(hpx, 2) - 1, 1));
    for (0..ENV_W) |i| {
        const xx: i32 = x0 + @as(i32, @intCast(i));
        const lo = @as(f32, @floatFromInt(ps.wave_lo[i])) / 128.0;
        const hi = @as(f32, @floatFromInt(ps.wave_hi[i])) / 128.0;
        const p = @max(@abs(lo), @abs(hi));
        const col = theme.waveRamp(p);
        const y_hi: i32 = mid - @as(i32, @intFromFloat(@round(hi * half)));
        const y_lo: i32 = mid - @as(i32, @intFromFloat(@round(lo * half)));
        const h: i32 = @max(y_lo - y_hi + 1, 1);
        if (h <= 1) {
            f.px(xx, mid, col);
            f.gpx(xx, mid, col.scale(theme.wave_glow_rim));
            continue;
        }
        f.vline(xx, y_hi, h, col);
        f.gvline(xx, y_hi, h, col.scale(theme.wave_glow_body));
        const rim = col.scale(theme.wave_glow_rim + theme.wave_glow_rim_amp * p);
        f.gpx(xx, y_hi, rim);
        f.gpx(xx, y_lo, rim);
    }

    // the markers stand ON the wave: loop solid, sustain dashed
    if (sc.loop and sc.loop_end > sc.loop_begin) {
        marker(f, x0, top, hpx, sc, sc.loop_begin, theme.WAVE_MARK, false);
        marker(f, x0, top, hpx, sc, sc.loop_end, theme.WAVE_MARK, false);
    }
    if (sc.sustain and sc.sus_end > sc.sus_begin) {
        marker(f, x0, top, hpx, sc, sc.sus_begin, theme.WAVE_MARK_SUS, true);
        marker(f, x0, top, hpx, sc, sc.sus_end, theme.WAVE_MARK_SUS, true);
    }
}

fn washSpan(f: *movy.Frame, x0: i32, top: i32, hpx: i32, sc: *const pcmedit.Scalars, a: u32, b: u32, col: theme.V3) void {
    const ca: i32 = @intCast(pcmedit.frameCol(sc, a));
    const cb: i32 = @intCast(pcmedit.frameCol(sc, b));
    f.rect(x0 + ca, top, @max(cb - ca + 1, 1), hpx, col);
}

fn marker(f: *movy.Frame, x0: i32, top: i32, hpx: i32, sc: *const pcmedit.Scalars, frame: u32, col: theme.V3, dashed: bool) void {
    const cx = x0 + @as(i32, @intCast(pcmedit.frameCol(sc, frame)));
    var y: i32 = 0;
    while (y < hpx) : (y += 1) {
        if (dashed and @mod(y, 2) == 1) continue;
        f.px(cx, top + y, col);
    }
}
