//! THE BLOCK BOUNCE's popup face (M39): the RUNNING bar, the PREVIEW
//! wave + knobs + destinations, the FAILED slip. The exportview
//! layer law verbatim: the text layer carries every number and state
//! (--dump-screen reads the whole popup, plus a block-glyph sparkline
//! twin of the wave), the pixel layer carries THE WAVE — its zone
//! punched TRANSPARENT (ch 0) after widgets.frame clears it opaque.
//! The wave itself speaks the sample editor's language: peak columns
//! on a midline, waveRamp ink, rim glow.

const std = @import("std");
const movy = @import("movy");
const canvas_mod = @import("canvas.zig");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const bounceedit = @import("bounceedit.zig");
const exportedit = @import("exportedit.zig");
const hud = @import("hud.zig");

pub const W: usize = 56;
pub const H: usize = 17;
const PAD: usize = 2;
/// the pixel wave zone: three text rows = six pixels tall
const BAR_ROW: usize = 3;
const BAR_ROWS: usize = 3;
const ENV_W = bounceedit.ENV_W;
const RATE: u64 = 48_000;

pub const Origin = struct { x: usize, y: usize, ok: bool };

pub fn origin(cols: usize, rows: usize) Origin {
    if (cols < W + 2 or rows < H + 2) return .{ .x = 0, .y = 0, .ok = false };
    return .{ .x = (cols - W) / 2, .y = (rows - H) / 2, .ok = true };
}

pub fn draw(c: *canvas_mod.TextCanvas, st: *const hud.State) void {
    const o = origin(c.w, c.h);
    if (!o.ok) return;
    widgets.frame(c, o.x, o.y, W, H, "BOUNCE BLOCK");
    drawScopeLine(c, st, o);
    switch (st.bnc.phase) {
        .running => drawRunning(c, st, o),
        .preview => drawPreview(c, st, o),
        .failed => drawFailed(c, st, o),
    }
}

fn label(c: *canvas_mod.TextCanvas, x: usize, y: usize, s: []const u8) void {
    c.putStr(x, y, s, theme.text_dim, theme.bg);
}

/// "P04 R00-1F CH05-08 [DUST]" — the mark, spelled in its own
/// dialects: pattern + rows are hex addresses, channels the console's
/// decimal (s48's law both ways).
fn drawScopeLine(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const bs = &st.bnc;
    var buf: [48]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "P{X:0>2} R{X:0>2}-{X:0>2} CH{d:0>2}-{d:0>2} {s}", .{
        bs.ctx.pattern,          bs.ctx.row0, bs.ctx.row1,
        @as(u32, bs.ctx.ch_lo) + 1, @as(u32, bs.ctx.ch_hi) + 1,
        bs.ctx.fam.label(),
    }) catch "";
    c.putStr(o.x + PAD, o.y + 1, line, theme.text_bright, theme.bg);
    if (bs.phase == .preview) {
        const sp = "SPACE plays it";
        c.putStr(o.x + W - PAD - sp.len, o.y + 1, sp, theme.text_dim, theme.bg);
    }
}

/// punch the wave zone transparent so the pixel layer shows through
fn punchZone(c: *canvas_mod.TextCanvas, o: Origin) void {
    var r: usize = 0;
    while (r < BAR_ROWS) : (r += 1)
        c.putRepeat(o.x + PAD, o.y + BAR_ROW + r, ENV_W, 0, theme.text, theme.bg);
}

fn drawRunning(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const bs = &st.bnc;
    var buf: [64]u8 = undefined;
    punchZone(c, o);
    const est = @max(bs.ctx.est_frames, 1);
    const pct: u64 = @min(99, bs.run.frames * 100 / est);
    var t1: [8]u8 = undefined;
    var t2: [8]u8 = undefined;
    const el = exportedit.timeText(&t1, bs.run.frames / RATE);
    const to = exportedit.timeText(&t2, est / RATE);
    const line = std.fmt.bufPrint(&buf, "{d}%   {s} / ~{s}   {d:.1}x", .{
        pct, el, to, bs.run.xrt,
    }) catch "";
    c.putStr(o.x + PAD, o.y + BAR_ROW + BAR_ROWS + 1, line, theme.text, theme.bg);
    c.putStr(o.x + PAD, o.y + H - 3, "rendering the block - ESC leaves", theme.text_dim, theme.bg);
}

fn drawFailed(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const bs = &st.bnc;
    c.putStr(o.x + PAD, o.y + 3, "FAILED", theme.mute_red, theme.bg);
    c.putStr(o.x + PAD + 8, o.y + 3, bs.message(), theme.text, theme.bg);
    c.putStr(o.x + PAD, o.y + 5, "nothing was written", theme.text_dim, theme.bg);
    widgets.button(c, o.x + PAD, o.y + H - 3, "OK", true);
}

fn drawPreview(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const bs = &st.bnc;
    const focus: bounceedit.Wid = @enumFromInt(bs.form.focused().id);
    var buf: [72]u8 = undefined;
    punchZone(c, o);

    // the sparkline twin — the wave a --dump-screen can read
    for (0..ENV_W) |i| {
        const amp: u32 = @max(
            @as(u32, @abs(@as(i32, bs.wave_hi[i]))),
            @as(u32, @abs(@as(i32, bs.wave_lo[i]))),
        );
        if (amp == 0) {
            c.put(o.x + PAD + i, o.y + BAR_ROW + BAR_ROWS, '.', theme.text_dim, theme.bg);
        } else {
            const step: u21 = @intCast(0x2581 + @as(u32, @min(amp * 8 / 128, 7)));
            c.put(o.x + PAD + i, o.y + BAR_ROW + BAR_ROWS, step, theme.text, theme.bg);
        }
    }

    // the numbers row: length, dress, peak, clips
    const secs = bs.frames / RATE;
    const ms = (bs.frames % RATE) * 1000 / RATE;
    const pk_db: f32 = if (bs.peak > 0) 20.0 * std.math.log10(bs.peak) else -120.0;
    const nline = std.fmt.bufPrint(&buf, "LEN {d}:{d:0>2}.{d:0>3}   48k   PEAK {d:.1} dB   CLIP {d}", .{
        secs / 60, secs % 60, ms, pk_db, bs.clips,
    }) catch "";
    c.putStr(o.x + PAD, o.y + BAR_ROW + BAR_ROWS + 1, nline, if (bs.clips > 0) theme.mute_red else theme.text, theme.bg);

    // NAME
    label(c, o.x + PAD, o.y + 8, "NAME");
    const editing = bs.form.editing;
    const name_val = if (editing) bs.form.editText() else bs.nameSlice();
    widgets.valueChip(c, o.x + 9, o.y + 8, bounceedit.NAME_MAX, name_val, focus == .name, editing);
    c.putStr(o.x + 9 + bounceedit.NAME_MAX + 1, o.y + 8, ".wav", theme.text, theme.bg);

    // MIXER / TAIL — the render knobs (the preview follows them)
    label(c, o.x + PAD, o.y + 9, "MIXER");
    widgets.button(c, o.x + 9, o.y + 9, if (bs.with_room) "AS YOU HEAR IT" else "RAW SONG", focus == .room);
    label(c, o.x + 30, o.y + 9, "TAIL");
    widgets.button(c, o.x + 35, o.y + 9, bs.tail.label(), focus == .tail);

    // FMT / CHANS / LOOP (the P## pair hidden without a module)
    label(c, o.x + PAD, o.y + 10, "FMT");
    widgets.button(c, o.x + 9, o.y + 10, switch (bs.format) {
        .pcm16 => "PCM16",
        .float32 => "FLOAT32",
    }, focus == .fmt);
    if (bs.ctx.has_module) {
        label(c, o.x + 22, o.y + 10, "CHANS");
        widgets.button(c, o.x + 28, o.y + 10, bs.chans.label(), focus == .chans);
        label(c, o.x + 40, o.y + 10, "LOOP");
        widgets.button(c, o.x + 45, o.y + 10, if (bs.loop) "ON" else "OFF", focus == .loop);

        // SLOT — its own row, wide enough for the occupant's name
        label(c, o.x + PAD, o.y + 11, "SLOT");
        const slot_txt: []const u8 = if (bs.slot == 0)
            "FULL - BKSP on the P## list clears one"
        else if (bs.slotOccupied(bs.slot))
            std.fmt.bufPrint(&buf, "P{X:0>2} {s}", .{ bs.slot, bs.slotName() }) catch "P??"
        else
            std.fmt.bufPrint(&buf, "P{X:0>2} (blank)", .{bs.slot}) catch "P??";
        widgets.valueChip(c, o.x + 9, o.y + 11, 34, slot_txt, focus == .slot, false);
    }

    // the inline receipt — the popup stays open after a write
    if (bs.msg_len > 0)
        c.putStr(o.x + PAD, o.y + 12, bs.message(), theme.solo_green, theme.bg);

    // the hint line teaches the focused field (the house rule)
    const frame32: u32 = @truncate(st.frame_no);
    var hbuf: [56]u8 = undefined;
    const hint = fieldHint(bs, focus, frame32, &hbuf);
    const hint_col = if (focus == .pslot and bs.confirmArmed(frame32))
        theme.mute_red
    else
        theme.text_dim;
    c.putStr(o.x + PAD, o.y + H - 4, hint, hint_col, theme.bg);

    widgets.button(c, o.x + PAD, o.y + H - 3, "WRITE WAV", focus == .wav);
    if (bs.ctx.has_module) {
        const pl = std.fmt.bufPrint(&buf, "WRITE P{X:0>2}", .{bs.slot}) catch "WRITE P##";
        widgets.button(c, o.x + 16, o.y + H - 3, if (bs.slot == 0) "P## FULL" else pl, focus == .pslot);
    }
    widgets.button(c, o.x + 32, o.y + H - 3, "CLOSE", focus == .close);
}

fn fieldHint(bs: *const bounceedit.State, focus: bounceedit.Wid, frame: u32, buf: []u8) []const u8 {
    return switch (focus) {
        .name => "the name - the wav's (never overwrites) and the P##'s",
        .room => if (bs.with_room)
            "SH+arrows: MIXER ON - EQ, sends and dynamics apply"
        else
            "SH+arrows: mixer untouched - the raw block",
        .tail => "CUT ends at the block edge - +Ns lets releases ring",
        .fmt => "the wav: PCM16 to share, FLOAT32 to master from",
        .chans => "the P## sample: STEREO as heard, MONO folds L+R",
        .loop => "ON writes the P## looping over its whole length",
        .slot => "SH+arrows walk the P## slots - up/down jump 10",
        .wav => if (bs.ctx.into.len == 0)
            "ENTER writes the wav beside the song"
        else if (std.mem.eql(u8, bs.ctx.into, "in Documents"))
            "ENTER writes the wav in Documents"
        else
            "ENTER writes the wav in your home folder",
        .pslot => blk: {
            if (bs.slot == 0) break :blk "every P## slot holds a sample";
            if (!bs.slotOccupied(bs.slot))
                break :blk std.fmt.bufPrint(buf, "ENTER writes the bounce into P{X:0>2}", .{bs.slot}) catch "ENTER writes it";
            if (bs.confirmArmed(frame))
                break :blk std.fmt.bufPrint(buf, "P{X:0>2} HOLDS {s} - ENTER AGAIN OVERWRITES", .{ bs.slot, bs.slotName() }) catch "ENTER AGAIN OVERWRITES";
            break :blk std.fmt.bufPrint(buf, "P{X:0>2} holds {s} - ENTER twice overwrites", .{ bs.slot, bs.slotName() }) catch "ENTER twice overwrites";
        },
        .close => "ESC closes too - the mark stays where it was",
    };
}

/// The pixel layer: RUNNING draws the envelope being born (export's
/// tape), PREVIEW draws THE WAVE in the sample editor's language —
/// min/max columns on a midline, waveRamp ink, rim glow.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (!st.bounce_popup) return;
    const bs = &st.bnc;
    if (bs.phase == .failed) return;
    const cols: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const o = origin(cols, rows);
    if (!o.ok) return;

    const x0: i32 = @intCast(o.x + PAD);
    const top: i32 = @intCast((o.y + BAR_ROW) * 2);
    const hpx: i32 = @intCast(BAR_ROWS * 2);
    f.rect(x0 - 1, top, @intCast(ENV_W + 2), hpx, theme.WAVE_SLOT);

    if (bs.phase == .running) {
        const est = @max(bs.ctx.est_frames, 1);
        const played: usize = @intCast(@min(
            @as(u64, ENV_W),
            bs.run.frames * ENV_W / est,
        ));
        for (0..ENV_W) |i| {
            const xx: i32 = x0 + @as(i32, @intCast(i));
            if (i < played) {
                const lv0 = @as(f32, @floatFromInt(bs.run.env[i])) / 255.0;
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

    // PREVIEW: the wave. wave_lo/hi are -128..127 of full scale.
    const mid = top + @divTrunc(hpx, 2);
    f.hline(x0, mid, @intCast(ENV_W), theme.WAVE_BASE);
    const half: f32 = @floatFromInt(@max(@divTrunc(hpx, 2) - 1, 1));
    for (0..ENV_W) |i| {
        const xx: i32 = x0 + @as(i32, @intCast(i));
        const lo = @as(f32, @floatFromInt(bs.wave_lo[i])) / 128.0;
        const hi = @as(f32, @floatFromInt(bs.wave_hi[i])) / 128.0;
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
}
