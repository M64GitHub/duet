//! XXXI THE WAV SHEET's dialog face: the RUNNING bar, the PREVIEW
//! (the sheet's wave, its slice ticks, the knobs), the FAILED slip.
//! The block bounce's layer law verbatim (`bounceview`): the text layer
//! carries every number and state — `--dump-screen --page sheet` reads
//! the whole popup, plus a block-glyph sparkline twin of the wave — and
//! the pixel layer carries THE WAVE, its zone punched TRANSPARENT after
//! `widgets.frame` clears it opaque.

const std = @import("std");
const movy = @import("movy");
const canvas_mod = @import("canvas.zig");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const sheetedit = @import("sheetedit.zig");
const hud = @import("hud.zig");

pub const W: usize = sheetedit.ENV_W + 2 * PAD;
pub const H: usize = 18;
const PAD: usize = 2;
/// the pixel wave zone: three text rows = six pixels tall
const BAR_ROW: usize = 3;
const BAR_ROWS: usize = 3;
const ENV_W = sheetedit.ENV_W;

/// The knob rows, and each knob's column (label, then its button).
const ROW_KEYS: usize = 9;
const ROW_SLICE: usize = 10;
const ROW_SOUND: usize = 11;
const ROW_FILE: usize = 12;
const ROW_MSG: usize = 13;

pub const Origin = struct { x: usize, y: usize, ok: bool };

pub fn origin(cols: usize, rows: usize) Origin {
    if (cols < W + 2 or rows < H + 2) return .{ .x = 0, .y = 0, .ok = false };
    return .{ .x = (cols - W) / 2, .y = (rows - H) / 2, .ok = true };
}

pub fn draw(c: *canvas_mod.TextCanvas, st: *const hud.State) void {
    const o = origin(c.w, c.h);
    if (!o.ok) return;
    widgets.frame(c, o.x, o.y, W, H, "WAV SHEET");
    drawScopeLine(c, st, o);
    switch (st.sht.phase) {
        .running => drawRunning(c, st, o),
        .preview => drawPreview(c, st, o),
        .failed => drawFailed(c, st, o),
    }
}

fn label(c: *canvas_mod.TextCanvas, x: usize, y: usize, s: []const u8) void {
    c.putStr(x, y, s, theme.text_dim, theme.bg);
}

/// "D03 INSANE BASS - 16 keys C-4..D#5": the instrument, by the rack's
/// own address, and the keys the sheet holds.
fn drawScopeLine(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ss = &st.sht;
    var buf: [64]u8 = undefined;
    var n0: [3]u8 = undefined;
    var n1: [3]u8 = undefined;
    const nm = ss.ctx.nameSlice();
    const line = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{
        &ss.ctx.addr, @as([]const u8, if (nm.len > 0) " " else ""), nm,
    }) catch "";
    c.putStr(o.x + PAD, o.y + 1, line, theme.text_bright, theme.bg);
    const keys = std.fmt.bufPrint(&buf, "{d} keys {s}..{s}", .{
        ss.k.notes, ss.keyName(0, &n0), ss.keyName(ss.k.notes - 1, &n1),
    }) catch "";
    c.putStr(o.x + W - PAD - keys.len, o.y + 1, keys, theme.text, theme.bg);
}

/// punch the wave zone transparent so the pixel layer shows through
fn punchZone(c: *canvas_mod.TextCanvas, o: Origin) void {
    var r: usize = 0;
    while (r < BAR_ROWS) : (r += 1)
        c.putRepeat(o.x + PAD, o.y + BAR_ROW + r, ENV_W, 0, theme.text, theme.bg);
}

fn drawRunning(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ss = &st.sht;
    var buf: [64]u8 = undefined;
    punchZone(c, o);
    var nb: [3]u8 = undefined;
    const at: u32 = @min(ss.run.done, ss.k.notes -| 1);
    const n: f32 = @floatFromInt(@max(ss.k.notes, 1));
    const pct: u32 = @intFromFloat(@min(99.0, (@as(f32, @floatFromInt(ss.run.done)) + ss.run.frac) * 100.0 / n));
    const line = std.fmt.bufPrint(&buf, "{d}/{d} keys   now {s}   {d}%", .{
        ss.run.done, ss.k.notes, ss.keyName(at, &nb), pct,
    }) catch "";
    c.putStr(o.x + PAD, o.y + BAR_ROW + BAR_ROWS + 1, line, theme.text, theme.bg);
    c.putStr(o.x + PAD, o.y + H - 3, "rendering every key alone - ESC leaves", theme.text_dim, theme.bg);
}

fn drawFailed(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ss = &st.sht;
    c.putStr(o.x + PAD, o.y + 3, "FAILED", theme.mute_red, theme.bg);
    c.putStr(o.x + PAD + 8, o.y + 3, ss.message(), theme.text, theme.bg);
    c.putStr(o.x + PAD, o.y + 5, "nothing was written", theme.text_dim, theme.bg);
    widgets.button(c, o.x + PAD, o.y + H - 3, "OK", true);
}

fn drawPreview(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ss = &st.sht;
    const focus: sheetedit.Wid = @enumFromInt(ss.form.focused().id);
    var buf: [80]u8 = undefined;
    punchZone(c, o);

    // the sparkline twin — the wave a --dump-screen can read
    for (0..ENV_W) |i| {
        const amp: u32 = @max(
            @as(u32, @abs(@as(i32, ss.wave_hi[i]))),
            @as(u32, @abs(@as(i32, ss.wave_lo[i]))),
        );
        if (amp == 0) {
            c.put(o.x + PAD + i, o.y + BAR_ROW + BAR_ROWS, '.', theme.text_dim, theme.bg);
        } else {
            const step: u21 = @intCast(0x2581 + @as(u32, @min(amp * 8 / 128, 7)));
            c.put(o.x + PAD + i, o.y + BAR_ROW + BAR_ROWS, step, theme.text, theme.bg);
        }
    }

    // the numbers: N x the slice = the length, the rate, and the peak
    // THE FILE will have (NORMALIZE puts it at -1 dBFS) — or, while the
    // knobs no longer describe it, that they do not
    const stale = ss.stale();
    const ms = ss.slice_frames * 1000 / @max(ss.rendered.rate, 1);
    const pk_db: f32 = if (ss.k.normalize and ss.peak > 0)
        -1.0
    else if (ss.peak > 0) 20.0 * std.math.log10(ss.peak) else -120.0;
    var d0: [16]u8 = undefined;
    var d1: [16]u8 = undefined;
    const nline = std.fmt.bufPrint(&buf, "{d} x {s} = {s}   {s}   PEAK {d:.1} dB", .{
        ss.slices,                          sheetedit.durText(&d0, ms),
        sheetedit.durText(&d1, ms * ss.slices), rateText(ss.rendered.rate),
        pk_db,
    }) catch "";
    const ny = o.y + BAR_ROW + BAR_ROWS + 1;
    if (stale and ss.tooLong()) {
        // past the hour: the length the knobs ask for, and the rail
        const tl = std.fmt.bufPrint(&buf, "{s} in all - too long, a sheet holds 1:00:00", .{
            sheetedit.durText(&d0, ss.totalMs()),
        }) catch "too long - a sheet holds an hour";
        c.putStr(o.x + PAD, ny, tl, theme.mute_red, theme.bg);
    } else if (stale) {
        c.putStr(o.x + PAD, ny, "the settings changed - RENDER makes the new sheet", theme.accent_hot, theme.bg);
    } else {
        c.putStr(o.x + PAD, ny, nline, theme.text, theme.bg);
    }

    // NOTES / FROM / NOTE / TAIL — what the sheet IS
    const y0 = o.y + ROW_KEYS;
    label(c, o.x + PAD, y0, "NOTES");
    var kb: [4]u8 = undefined;
    widgets.button(c, o.x + 8, y0, std.fmt.bufPrint(&kb, "{d}", .{ss.k.notes}) catch "?", focus == .notes);
    var fb: [3]u8 = undefined;
    label(c, o.x + 16, y0, "FROM");
    widgets.button(c, o.x + 21, y0, ss.keyName(0, &fb), focus == .from);
    label(c, o.x + 30, y0, "NOTE");
    widgets.button(c, o.x + 35, y0, ss.k.len.label(), focus == .note);
    label(c, o.x + 45, y0, "TAIL");
    widgets.button(c, o.x + 50, y0, ss.k.tail.label(), focus == .tail);
    // ... and what that is in time, at the song's own tempo
    const tempo = if (ss.ctx.swm)
        std.fmt.bufPrint(buf[48..], "at the SWM tempo", .{}) catch ""
    else
        std.fmt.bufPrint(buf[48..], "speed {d} tempo {d}", .{ ss.ctx.speed, ss.ctx.tempo }) catch "";
    var sd: [16]u8 = undefined;
    const sline = std.fmt.bufPrint(buf[0..48], "{s} + {s} = {s} a key, ", .{
        ss.k.len.label(), ss.k.tail.label(), sheetedit.durText(&sd, ss.sliceMs()),
    }) catch "";
    label(c, o.x + 8, o.y + ROW_SLICE, sline);
    label(c, o.x + 8 + sline.len, o.y + ROW_SLICE, tempo);

    // MIXER / NORMALIZE
    const y1 = o.y + ROW_SOUND;
    label(c, o.x + PAD, y1, "MIXER");
    widgets.button(c, o.x + 8, y1, if (ss.k.mixer) "AS YOU HEAR IT" else "RAW INSTRUMENT", focus == .mixer);
    label(c, o.x + 30, y1, "NORMALIZE");
    widgets.button(c, o.x + 40, y1, if (ss.k.normalize) "ON" else "OFF", focus == .normalize);

    // RATE / CHANS / MARKERS — the file's shape
    const y2 = o.y + ROW_FILE;
    label(c, o.x + PAD, y2, "RATE");
    widgets.button(c, o.x + 8, y2, rateText(ss.k.rate), focus == .rate);
    label(c, o.x + 22, y2, "CHANS");
    widgets.button(c, o.x + 28, y2, if (ss.k.mono) "MONO" else "STEREO", focus == .chans);
    label(c, o.x + 40, y2, "MARKERS");
    widgets.button(c, o.x + 48, y2, if (ss.k.markers) "M8" else "--", focus == .markers);

    // the inline receipt — the popup stays open after a write
    if (ss.msg_len > 0) {
        // a long file name ends in an ellipsis, never mid-glyph off the frame
        const m = ss.message();
        const mc = if (ss.msg_warn) theme.mute_red else theme.solo_green;
        if (m.len <= ENV_W) {
            c.putStr(o.x + PAD, o.y + ROW_MSG, m, mc, theme.bg);
        } else {
            c.putStr(o.x + PAD, o.y + ROW_MSG, m[0 .. ENV_W - 1], mc, theme.bg);
            c.put(o.x + PAD + ENV_W - 1, o.y + ROW_MSG, 0x2026, mc, theme.bg); // …
        }
    }

    // the hint line teaches the focused field (the house rule)
    var hbuf: [64]u8 = undefined;
    c.putStr(o.x + PAD, o.y + H - 4, fieldHint(ss, focus, &hbuf), theme.text_dim, theme.bg);

    widgets.button(c, o.x + PAD, o.y + H - 3, "WRITE WAV...", focus == .wav);
    widgets.button(c, o.x + 20, o.y + H - 3, "CLOSE", focus == .close);
    // [ RENDER ] (m64, s175): the knobs render nothing by themselves, so
    // the button that does is LIT while the preview is stale
    if (stale and focus != .render)
        litButton(c, o.x + 31, o.y + H - 3, "RENDER")
    else
        widgets.button(c, o.x + 31, o.y + H - 3, "RENDER", focus == .render);
    // a hint knows what its own key will do (GOTCHAS): no IT player, no
    // preview — the file still plays anywhere
    const sp = if (ss.ctx.can_play) "SPACE: listen" else "no preview (SWM)";
    c.putStr(o.x + W - PAD - sp.len, o.y + H - 3, sp, theme.text_dim, theme.bg);
}

/// A button asking to be pressed: the chip's ground, the accent ink.
fn litButton(c: *canvas_mod.TextCanvas, x: usize, y: usize, lbl: []const u8) void {
    c.putStr(x, y, "[ ", theme.button_bg, theme.button_bg);
    c.putStr(x + 2, y, lbl, theme.accent_hot, theme.button_bg);
    c.putStr(x + 2 + lbl.len, y, " ]", theme.button_bg, theme.button_bg);
}

pub fn rateText(rate: u32) []const u8 {
    return if (rate == 48000) "48 kHz" else "44.1 kHz";
}

/// One line per field, inside the popup's 56 columns.
fn fieldHint(ss: *const sheetedit.State, focus: sheetedit.Wid, buf: []u8) []const u8 {
    return switch (focus) {
        .notes => "SH+arrows: 12 24 36 48 60 keys, a semitone apart",
        .from => std.fmt.bufPrint(buf, "SH+arrows: the first key, a C - opened at jam oct {d}", .{ss.k.oct}) catch "the first key",
        .note => "held: 1/16 .. 1/1 .. 64/1 - SH+UP/DOWN doubles/halves",
        .tail => "the release after it: -- .. 64/1, SH+UP/DOWN x2 or /2",
        .mixer => if (ss.k.mixer)
            "the strip, its sends and the master, as you hear it"
        else
            "the instrument alone: no strip, sends or master",
        .normalize => if (ss.k.normalize)
            "one gain for the whole sheet: its peak to -1 dBFS"
        else
            "the level as rendered - quiet keys stay quiet",
        .rate => "44.1 kHz is the M8's; 48 kHz for a DAW at 48",
        .chans => if (ss.k.mono) "MONO folds L+R into one channel" else "STEREO as heard",
        .markers => if (ss.k.markers)
            "a cue point at every key: the M8's SLICE FILE reads them"
        else
            "no markers - the M8's SLICE 16/32 cuts equal parts too",
        .wav => if (ss.stale())
            "the settings changed - RENDER first, then write"
        else
            "ENTER picks the folder and the name, then writes",
        .close => "ESC closes too - nothing is written",
        .render => if (ss.tooLong())
            "too long to render - fewer keys, or a shorter NOTE/TAIL"
        else if (ss.stale())
            "ENTER renders the sheet with these settings"
        else
            "ENTER renders it again - the settings are the sheet's",
    };
}

/// The pixel layer: RUNNING draws the keys being born (the bounce's
/// tape), PREVIEW draws THE SHEET — min/max columns on a midline in the
/// sample editor's language, and a dim tick where each key starts, so
/// the equal slices a sampler will cut are visible before it cuts them.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (!st.sheet_popup) return;
    const ss = &st.sht;
    if (ss.phase == .failed) return;
    const cols: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const o = origin(cols, rows);
    if (!o.ok) return;

    const x0: i32 = @intCast(o.x + PAD);
    const top: i32 = @intCast((o.y + BAR_ROW) * 2);
    const hpx: i32 = @intCast(BAR_ROWS * 2);
    f.rect(x0 - 1, top, @intCast(ENV_W + 2), hpx, theme.WAVE_SLOT);

    if (ss.phase == .running) {
        const n: usize = @max(ss.k.notes, 1);
        // the keys done AND the way into the next (a long key moves the head)
        const into: usize = @intFromFloat(@as(f32, @floatFromInt(ENV_W)) * ss.run.frac / @as(f32, @floatFromInt(n)));
        const played: usize = @min(ENV_W, ss.run.done * ENV_W / n + into);
        for (0..ENV_W) |i| {
            const xx: i32 = x0 + @as(i32, @intCast(i));
            if (i < played) {
                const lv0 = @as(f32, @floatFromInt(ss.run.env[i])) / 255.0;
                const lv = std.math.pow(f32, lv0, theme.export_gamma);
                const h: i32 = 1 + @as(i32, @intFromFloat(lv * 5.0));
                const col = theme.mixV3(theme.EXPORT_BAR_LO, theme.EXPORT_BAR_HI, lv);
                var y2: i32 = 0;
                while (y2 < h) : (y2 += 1) f.px(xx, top + hpx - 1 - y2, col);
                f.gpx(xx, top + hpx - h, col.scale(theme.export_glow_tip));
            } else {
                f.px(xx, top + hpx - 1, theme.EXPORT_BAR_HI.scale(theme.export_ghost));
            }
        }
        if (played < ENV_W) {
            const hx: i32 = x0 + @as(i32, @intCast(played));
            var y2: i32 = 0;
            while (y2 < hpx) : (y2 += 1) {
                f.px(hx, top + y2, theme.EXPORT_HEAD);
                f.gpx(hx, top + y2, theme.EXPORT_HEAD.scale(theme.export_glow_head));
            }
        }
        return;
    }

    // PREVIEW: the slice ticks first, under the wave. A STALE preview
    // draws faded and without glow — it is the sheet the knobs USED to
    // describe, kept so the hand still sees what it is changing from
    const fade: f32 = if (ss.stale()) 0.35 else 1.0;
    if (ss.slices > 1) {
        for (1..ss.slices) |k| {
            const xx: i32 = x0 + @as(i32, @intCast(k * ENV_W / ss.slices));
            f.vline(xx, top, hpx, theme.WAVE_BASE);
        }
    }
    const mid = top + @divTrunc(hpx, 2);
    f.hline(x0, mid, @intCast(ENV_W), theme.WAVE_BASE);
    const half: f32 = @floatFromInt(@max(@divTrunc(hpx, 2) - 1, 1));
    for (0..ENV_W) |i| {
        const xx: i32 = x0 + @as(i32, @intCast(i));
        const lo = @as(f32, @floatFromInt(ss.wave_lo[i])) / 128.0;
        const hi = @as(f32, @floatFromInt(ss.wave_hi[i])) / 128.0;
        const p = @max(@abs(lo), @abs(hi));
        if (p == 0) continue;
        const col = theme.waveRamp(p).scale(fade);
        const y_hi: i32 = mid - @as(i32, @intFromFloat(@round(hi * half)));
        const y_lo: i32 = mid - @as(i32, @intFromFloat(@round(lo * half)));
        const h: i32 = @max(y_lo - y_hi + 1, 1);
        f.vline(xx, y_hi, h, col);
        if (fade < 1.0) continue;
        f.gvline(xx, y_hi, h, col.scale(theme.wave_glow_body));
        const rim = col.scale(theme.wave_glow_rim + theme.wave_glow_rim_amp * p);
        f.gpx(xx, y_hi, rim);
        f.gpx(xx, y_lo, rim);
    }
}
