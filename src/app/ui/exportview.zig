//! THE BOUNCE's popup face (M18, I.4b): the SETUP form, the RUNNING
//! bar, the DONE receipt. Two layers, one geometry: the text layer
//! carries every number and state (so --dump-screen sees the whole
//! popup), the pixel layer carries THE WAVEFORM BEING BORN — the
//! bar zone's cells are punched TRANSPARENT (ch 0) after
//! widgets.frame clears them opaque, because a space would hide the
//! pixels (GOTCHAS § movy).

const std = @import("std");
const movy = @import("movy");
const canvas_mod = @import("canvas.zig");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const exportedit = @import("exportedit.zig");
const hud = @import("hud.zig");

pub const W: usize = 56;
pub const H: usize = 15;
const PAD: usize = 2;
const LBL_X: usize = PAD; // label column
const VAL_X: usize = 10; // value column
/// the pixel bar zone: two text rows = four pixels tall
const BAR_ROW: usize = 3; // relative to the popup's top
const BAR_ROWS: usize = 2;
const ENV_W = exportedit.ENV_W;
/// the engine's one rate — lengths on this face are frames/48k
const RATE: u64 = 48_000;

pub const Origin = struct { x: usize, y: usize, h: usize, ok: bool };

/// SETUP grows four rows when stems are on the menu (the checklist).
pub fn height(st: *const hud.State) usize {
    return if (st.exp.phase == .setup and st.exp.write_mode != .mix and
        st.exp.ctx.strip_count > 0) H + 4 else H;
}

pub fn origin(cols: usize, rows: usize, hh: usize) Origin {
    if (cols < W + 2 or rows < hh + 2) return .{ .x = 0, .y = 0, .h = hh, .ok = false };
    return .{ .x = (cols - W) / 2, .y = (rows - hh) / 2, .h = hh, .ok = true };
}

pub fn draw(c: *canvas_mod.TextCanvas, st: *const hud.State) void {
    const o = origin(c.w, c.h, height(st));
    if (!o.ok) return;
    widgets.frame(c, o.x, o.y, W, o.h, "EXPORT AUDIO");
    switch (st.exp.phase) {
        .setup => drawSetup(c, st, o),
        .running => drawRunning(c, st, o),
        .done, .failed => drawDone(c, st, o),
    }
}

fn label(c: *canvas_mod.TextCanvas, x: usize, y: usize, s: []const u8) void {
    c.putStr(x, y, s, theme.text_dim, theme.bg);
}

fn drawSetup(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ex = &st.exp;
    const focus: exportedit.Wid = @enumFromInt(ex.form.focused().id);
    var buf: [64]u8 = undefined;

    // FILE — the name chip, the extension follows the format
    label(c, o.x + LBL_X, o.y + 2, "FILE");
    const editing = ex.form.editing;
    const name_val = if (editing) ex.form.editText() else ex.nameSlice();
    widgets.valueChip(c, o.x + VAL_X, o.y + 2, exportedit.NAME_MAX, name_val, focus == .file, editing);
    c.putStr(o.x + VAL_X + exportedit.NAME_MAX + 1, o.y + 2, ".wav", theme.text, theme.bg);

    // LENGTH + FADE
    label(c, o.x + LBL_X, o.y + 4, "LENGTH");
    const entry = ex.form.numEntry();
    var lbuf: [16]u8 = undefined;
    const len_txt: []const u8 = if (entry.len > 0 and focus == .length)
        entry
    else if (ex.len_auto) blk: {
        var tb: [8]u8 = undefined;
        const tt = exportedit.timeText(&tb, ex.ctx.est_secs);
        break :blk std.fmt.bufPrint(&lbuf, "AUTO ~{s}", .{tt}) catch "AUTO";
    } else blk: {
        var tb: [8]u8 = undefined;
        break :blk std.fmt.bufPrint(&lbuf, "{s}", .{exportedit.timeText(&tb, ex.len_secs)}) catch "?";
    };
    widgets.valueChip(c, o.x + VAL_X, o.y + 4, 11, len_txt, focus == .length, false);
    label(c, o.x + 26, o.y + 4, "FADE");
    const fade_txt: []const u8 = if (entry.len > 0 and focus == .fade)
        entry
    else if (ex.fade_secs == 0)
        "OFF"
    else
        std.fmt.bufPrint(&buf, "{d} s", .{ex.fade_secs}) catch "?";
    widgets.valueChip(c, o.x + 32, o.y + 4, 6, fade_txt, focus == .fade, false);
    label(c, o.x + 40, o.y + 4, "TAIL");
    if (ex.hasTail() or focus == .tail) {
        widgets.button(c, o.x + 45, o.y + 4, ex.tail.label(), focus == .tail);
    } else c.putStr(o.x + 47, o.y + 4, ex.tail.label(), theme.text_dim, theme.bg);

    // THE HONESTY SWITCH + FORMAT. It is "the room" everywhere inside
    // this program, and on screen it is not: nothing else the user can
    // see teaches that word (the mixer page never says it), so the
    // switch names what it DOES — the bounce sounds like the app, or it
    // does not (m64, s61: "our users are not familiar with 'the rig'
    // and 'the room'").
    label(c, o.x + LBL_X, o.y + 6, "MIXER");
    widgets.button(c, o.x + VAL_X, o.y + 6, if (ex.with_room) "AS YOU HEAR IT" else "RAW SONG", focus == .room);
    label(c, o.x + 30, o.y + 6, "FMT");
    widgets.button(c, o.x + 35, o.y + 6, switch (ex.format) {
        .pcm16 => "PCM16",
        .float32 => "FLOAT32",
    }, focus == .format);

    // WRITE
    label(c, o.x + LBL_X, o.y + 8, "WRITE");
    widgets.button(c, o.x + VAL_X, o.y + 8, switch (ex.write_mode) {
        .mix => "MIX",
        .stems => "STEMS",
        .both => "MIX+STEMS",
    }, focus == .write);

    // the stems checklist (I.4c): 8 per row, ticked = will bounce;
    // saved-muted and empty strips start unticked and say why by ink
    if (ex.write_mode != .mix and ex.ctx.strip_count > 0) {
        var lb: [8]u8 = undefined;
        const shown: usize = @min(@as(usize, ex.ctx.strip_count), 24);
        for (0..shown) |i| {
            const sp = ex.ctx.strips[i];
            const x = o.x + PAD + (i % 8) * 6;
            const y = o.y + 9 + i / 8;
            const on = ex.stems_sel >> @intCast(i) & 1 == 1;
            const curs = ex.in_stems and ex.stems_cur == i;
            const tick: u21 = if (on) 'x' else '.';
            const lab = switch (sp.kind) {
                .chan => std.fmt.bufPrint(&lb, "CH{d:0>2}", .{sp.idx + 1}) catch "CH??",
                .chip => std.fmt.bufPrint(&lb, "SID{d}", .{sp.idx + 1}) catch "SID?",
                .syn => std.fmt.bufPrint(&lb, "DUST{d}", .{sp.idx + 1}) catch "DUST",
                .dusk => std.fmt.bufPrint(&lb, "DUSK{d}", .{sp.idx + 1}) catch "DUSK",
            };
            const fg = if (curs)
                theme.focus_fg
            else if (sp.muted)
                theme.mute_red
            else if (sp.empty)
                theme.text_dim
            else if (on)
                theme.text_bright
            else
                theme.text_dim;
            const bg = if (curs) theme.focus_bg else theme.bg;
            c.put(x, y, tick, fg, bg);
            c.putStr(x + 1, y, lab, fg, bg);
        }
        if (ex.ctx.strip_count > 24) {
            var mb: [16]u8 = undefined;
            const more = std.fmt.bufPrint(&mb, "+{d} more", .{ex.ctx.strip_count - 24}) catch "";
            c.putStr(o.x + W - PAD - more.len, o.y + 11, more, theme.text_dim, theme.bg);
        }
        var cb: [56]u8 = undefined;
        const cnt = std.fmt.bufPrint(&cb, "{d}/{d} ticked   SPACE tick  A all  N none  I inv", .{
            ex.selCount(), ex.ctx.strip_count,
        }) catch "";
        c.putStr(o.x + PAD, o.y + 12, cnt, theme.text_dim, theme.bg);
    }

    // the hint line teaches the focused field (the house rule)
    const hint: []const u8 = if (ex.in_stems)
        "the checklist: UP back to WRITE, DOWN lands on RENDER"
    else
        fieldHint(ex, focus);
    c.putStr(o.x + PAD, o.y + o.h - 5, hint, theme.text_dim, theme.bg);
    // wherever the cursor is: what he hears now and the WAV will not have
    c.putStr(o.x + PAD, o.y + o.h - 4, ex.notInWav(), theme.mute_red, theme.bg);

    widgets.button(c, o.x + VAL_X, o.y + o.h - 3, "RENDER", focus == .render and !ex.in_stems);
    widgets.button(c, o.x + W - 12, o.y + o.h - 3, "CLOSE", focus == .close and !ex.in_stems);
}

fn fieldHint(ex: *const exportedit.State, focus: exportedit.Wid) []const u8 {
    return switch (focus) {
        .file => if (std.mem.eql(u8, ex.ctx.into, "in Documents"))
            "the name - written in Documents, never overwrites"
        else if (ex.ctx.into.len > 0)
            "the name - written in your home folder"
        else
            "the name - written beside the song, never overwrites",
        .length => if (ex.ctx.swm_only)
            "SWM loops forever: digits m:ss set the length"
        else
            "digits m:ss - 0 or BKSP = AUTO - SH+arrows nudge",
        .fade => "fade out over the last N seconds - 0 = off",
        .tail => if (ex.ctx.swm_only)
            "SWM loops forever: LENGTH is the file, no TAIL"
        else if (!ex.hasTail())
            "a typed LENGTH is the whole file: no TAIL"
        else if (ex.tail == .off)
            "SH+arrows: CUT ends with the song - for a loop"
        else
            "SH+arrows: what still rings - CUT is for a loop",
        // the RINGS (s59): the KEYS come first, because the popup
        // is 56 wide and the tail is what a long line loses
        .room => if (ex.ctx.room_armed)
            "SH+arrows: MIXER ON - EQ, comp and limiter apply"
        else
            "SH+arrows: mixer untouched - same render either way",
        .format => "SH+arrows: PCM16 to share, FLOAT32 to master from",
        .write => "SH+arrows - stems: one wav per mixer strip",
        .render => "ENTER renders it - a report follows when it is done",
        .close => "ESC closes too",
    };
}

fn drawRunning(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ex = &st.exp;
    const run = &ex.run;
    var buf: [64]u8 = undefined;

    // what is being written, and in what dress
    const nm = std.fmt.bufPrint(&buf, "{s}.wav", .{ex.nameSlice()}) catch ex.nameSlice();
    c.putStr(o.x + PAD, o.y + 1, nm, theme.text_bright, theme.bg);
    const fmt_txt: []const u8 = switch (ex.format) {
        .pcm16 => "PCM16 48k",
        .float32 => "FLOAT32 48k",
    };
    c.putStr(o.x + W - PAD - fmt_txt.len, o.y + 1, fmt_txt, theme.text_dim, theme.bg);

    // the pixel zone: punch the frame's spaces TRANSPARENT so the
    // waveform shows through (a space is opaque — GOTCHAS § movy)
    var r: usize = 0;
    while (r < BAR_ROWS) : (r += 1)
        c.putRepeat(o.x + PAD, o.y + BAR_ROW + r, ENV_W, 0, theme.text, theme.bg);

    // the numbers row — the text twin --dump-screen reads
    const pct: u64 = if (run.total_frames == 0)
        0
    else if (run.exact)
        @min(100, run.frames * 100 / run.total_frames)
    else
        @min(99, run.frames * 100 / run.total_frames);
    var t1: [8]u8 = undefined;
    var t2: [8]u8 = undefined;
    const el = exportedit.timeText(&t1, run.frames / RATE);
    const to = exportedit.timeText(&t2, run.total_frames / RATE);
    const line = std.fmt.bufPrint(&buf, "{d}%   {s} / {s}{s}   {d:.1}x", .{
        pct, el, to, if (run.exact) "" else "~", run.xrt,
    }) catch "";
    c.putStr(o.x + PAD, o.y + BAR_ROW + BAR_ROWS + 1, line, theme.text, theme.bg);

    // multi-part bounce: the part's own name + the TOTAL bar
    if (run.stem_count > 0) {
        const sline = std.fmt.bufPrint(&buf, "{s}  {d}/{d}", .{
            run.stemLabel(), run.stem_idx, run.stem_count,
        }) catch "";
        c.putStr(o.x + W - PAD - sline.len, o.y + BAR_ROW + BAR_ROWS + 1, sline, theme.text, theme.bg);
        const ty = o.y + BAR_ROW + BAR_ROWS + 3;
        c.putStr(o.x + PAD, ty, "TOTAL", theme.text_dim, theme.bg);
        const cells: usize = 30;
        const done_parts: u64 = if (run.stem_idx > 0) run.stem_idx - 1 else 0;
        const frac_num: u64 = done_parts * 1000 +
            @min(@as(u64, 1000), run.frames * 1000 / @max(1, run.total_frames));
        const fill: usize = @intCast(@min(@as(u64, cells), frac_num * cells / (@as(u64, run.stem_count) * 1000)));
        c.putRepeat(o.x + PAD + 7, ty, fill, 0x2588, theme.text_bright, theme.bg);
        c.putRepeat(o.x + PAD + 7 + fill, ty, cells - fill, 0x2591, theme.text_dim, theme.bg);
        const tl = std.fmt.bufPrint(&buf, "{d}/{d}", .{ done_parts, run.stem_count }) catch "";
        c.putStr(o.x + PAD + 9 + cells, ty, tl, theme.text, theme.bg);
    }

    // the armed abort speaks, in the traffic red
    const frame32: u32 = @truncate(st.frame_no);
    if (ex.abortArmed(frame32)) {
        c.putStr(o.x + PAD, o.y + o.h - 3, "ESC AGAIN to abort", theme.mute_red, theme.bg);
    } else {
        c.putStr(o.x + PAD, o.y + o.h - 3, "ESC abort (twice)", theme.text_dim, theme.bg);
    }
}

fn drawDone(c: *canvas_mod.TextCanvas, st: *const hud.State, o: Origin) void {
    const ex = &st.exp;
    const rc = &ex.rc;
    var buf: [80]u8 = undefined;

    const head: []const u8 = if (ex.phase == .failed)
        "FAILED"
    else if (rc.aborted)
        "ABORTED"
    else
        "BOUNCED";
    const head_col = if (ex.phase == .failed or rc.aborted) theme.mute_red else theme.solo_green;
    c.putStr(o.x + PAD, o.y + 2, head, head_col, theme.bg);
    if (ex.phase == .failed) {
        c.putStr(o.x + PAD + 8, o.y + 2, rc.message(), theme.text, theme.bg);
        c.putStr(o.x + PAD, o.y + 4, "nothing was written", theme.text_dim, theme.bg);
    } else if (rc.aborted) {
        c.putStr(o.x + PAD, o.y + 4, rc.message(), theme.text_dim, theme.bg);
    } else {
        // stems-only bounces name the DIR they filled, not a mix that
        // never existed; MIX+STEMS names both
        const nm: []const u8 = if (ex.write_mode == .stems)
            std.fmt.bufPrint(&buf, "{s}/", .{rc.message()}) catch ""
        else if (rc.stems)
            std.fmt.bufPrint(&buf, "{s}.wav + {s}/", .{ ex.nameSlice(), rc.message() }) catch ""
        else
            std.fmt.bufPrint(&buf, "{s}.wav", .{ex.nameSlice()}) catch "";
        c.putStr(o.x + PAD + 9, o.y + 2, nm, theme.text_bright, theme.bg);
        if (PAD + 9 + nm.len + 1 + ex.ctx.into.len + 2 <= W)
            c.putStr(o.x + PAD + 9 + nm.len + 1, o.y + 2, ex.ctx.into, theme.text_dim, theme.bg);

        var tb: [8]u8 = undefined;
        const dur = exportedit.timeText(&tb, rc.frames / RATE);
        const mb = @as(f64, @floatFromInt(rc.bytes)) / 1e6;
        const l1 = std.fmt.bufPrint(&buf, "{s}   {s} 48k   {d:.1} MB   {d:.1}x realtime", .{
            dur, switch (ex.format) {
                .pcm16 => @as([]const u8, "PCM16"),
                .float32 => "FLOAT32",
            }, mb, rc.xrt,
        }) catch "";
        c.putStr(o.x + PAD, o.y + 4, l1, theme.text, theme.bg);

        const pk_db: f32 = if (rc.peak > 0) 20.0 * std.math.log10(rc.peak) else -120.0;
        const l2 = std.fmt.bufPrint(&buf, "peak {d:.1} dB   comp {d:.1}   lim {d:.1}   {d} clipped", .{
            pk_db, -rc.gr_comp_db, -rc.gr_lim_db, rc.clips,
        }) catch "";
        c.putStr(o.x + PAD, o.y + 6, l2, if (rc.clips > 0) theme.mute_red else theme.text, theme.bg);

        // THE STEMS LAW, said whole (s123): a stem pass silences every
        // nonlinear stage — the master DYN, the DRIVE and every DUCK
        // (bounce.zig) — and the box used to name the first alone. Two
        // rows; the file count is right-aligned on the LAST of them,
        // in a 52-column box (s122: a 50-char line once ran into it)
        const room_line: []const u8 = if (rc.stems and ex.with_room)
            "as you hear it - the stems skip the master DYN,"
        else if (rc.stems)
            "raw song - raw stems"
        else if (ex.with_room)
            "as you hear it"
        else
            "raw song";
        const room_line2: ?[]const u8 = if (rc.stems and ex.with_room)
            "the DRIVE and every DUCK (nonlinear stages)"
        else
            null;
        c.putStr(o.x + PAD, o.y + 8, room_line, theme.text_dim, theme.bg);
        var count_y = o.y + 8;
        if (room_line2) |second| {
            c.putStr(o.x + PAD, o.y + 9, second, theme.text_dim, theme.bg);
            count_y = o.y + 9;
        }
        if (rc.files > 1) {
            const l3 = std.fmt.bufPrint(&buf, "{d} files", .{rc.files}) catch "";
            c.putStr(o.x + W - PAD - l3.len, count_y, l3, theme.text_dim, theme.bg);
        }
    }
    widgets.button(c, o.x + VAL_X, o.y + o.h - 3, "OK", true);
}

/// The waveform being born — pixel layer only, RUNNING only. The zone
/// behind the transparent cells is repainted black first (page pixels
/// live back there), then played slots rise as gradient mini-columns
/// with tip glow, the road ahead is a ghost lane, and the sweep head
/// shines at the write position.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (!st.export_popup or st.exp.phase != .running) return;
    const cols: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const o = origin(cols, rows, height(st));
    if (!o.ok) return;
    const run = &st.exp.run;

    const x0: i32 = @intCast(o.x + PAD);
    const top: i32 = @intCast((o.y + BAR_ROW) * 2);
    const hpx: i32 = @intCast(BAR_ROWS * 2);
    const black = theme.EXPORT_BAR_LO.scale(0.0);
    var yy: i32 = top;
    while (yy < top + hpx) : (yy += 1) {
        var xx: i32 = x0 - 1;
        while (xx <= x0 + @as(i32, @intCast(ENV_W))) : (xx += 1) f.px(xx, yy, black);
    }

    const played: usize = @intCast(@min(
        @as(u64, ENV_W),
        run.frames * ENV_W / @max(1, run.total_frames),
    ));
    for (0..ENV_W) |i| {
        const xx: i32 = x0 + @as(i32, @intCast(i));
        if (i < played) {
            const lv0 = @as(f32, @floatFromInt(run.env[i])) / 255.0;
            const lv = std.math.pow(f32, lv0, theme.export_gamma);
            const h: i32 = 1 + @as(i32, @intFromFloat(lv * 3.0));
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
}
