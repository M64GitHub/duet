//! SWM SONG — the SID half of the arrange rung (TAB flips to it in
//! co-play). A `.swm` has ONE ORDERLIST PER TRACK, so where the IT face
//! is a single list this one is a MATRIX: a column per track, a row per
//! sequence position, ragged because each track ends or jumps on its own.
//!
//! READ-ONLY in this milestone — the cursor browses, ENTER shows that
//! cell's pattern on the grid, and the SUBTUNE selector (the M6c
//! leftover: `--subtune` worked, no key did) lives here because a
//! subtune IS a set of orderlists. Editing arrives with the entry
//! surgery `swmod.SeqIter`'s header describes: jump operands are byte
//! offsets and have to be relocated, or 142/143 round trips stop being
//! byte-identical.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const swmod = @import("../sid/swmod.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = 7; // header (3) + subtune line + gap + column head
const POS_W: usize = 4; // "000 "
const CELL_W: usize = 5; // four glyphs + a gap

pub fn listHeight(rows: usize) usize {
    return if (rows > TOP + 3) rows - TOP - 3 else 1;
}

/// One entry as the matrix prints it, four glyphs wide. Patterns read as
/// numbers and everything else as a symbol, so a column of pattern
/// numbers with two seq-FX in it looks like exactly that at a glance.
pub fn entryText(e: swmod.SeqEntry, out: *[4]u8) []const u8 {
    return switch (e) {
        .pattern => |p| std.fmt.bufPrint(out, "{d:0>2}", .{p}) catch "??",
        .transpose => |s| if (s == 0)
            " 00"
        else
            (std.fmt.bufPrint(out, "{c}{d:0>2}", .{
                @as(u8, if (s < 0) '-' else '+'), @abs(s),
            }) catch "+??"),
        .volume => |v| std.fmt.bufPrint(out, "V{d:0>2}", .{v}) catch "V??",
        .tempo => |v| std.fmt.bufPrint(out, "S{d:0>2}", .{v}) catch "S??",
        .separator => "----", // a rule; ASCII, because putStr is byte-wise
        .end => "END",
        .jump => |target| if (target & 0x80 != 0)
            (std.fmt.bufPrint(out, "U{d:0>2}", .{target & 0x7F}) catch "U??")
        else
            (std.fmt.bufPrint(out, "J{d:0>3}", .{target}) catch "J???"),
    };
}

/// THE JUMP OPERAND IS A ROW NUMBER on screen (SID-Wizard's own display
/// convention, and the one the SWI editor already uses for `$FE`): the
/// file stores a BYTE OFFSET, and the two stop agreeing the moment a
/// two-byte entry sits earlier in the list. Convert on the way out —
/// and, when editing lands, on the way back in.
pub fn displayEntry(seq: []const u8, e: swmod.SeqEntry) swmod.SeqEntry {
    return switch (e) {
        .jump => |target| if (target & 0x80 != 0)
            e // a subtune jump names a subtune, not a position
        else
            .{ .jump = @intCast(@min(swmod.seqEntryAt(seq, target), 127)) },
        else => e,
    };
}

fn entryColor(e: swmod.SeqEntry) theme.Rgb {
    return switch (e) {
        .pattern => theme.text_bright,
        .transpose, .volume, .tempo => theme.sid_hdr,
        .separator => theme.dots,
        .end => theme.pink_dim,
        .jump => theme.accent_hot,
    };
}

/// The sequence a (subtune, track) pair walks, or null when the module
/// does not have that many.
pub fn seqOf(sm: *const swmod.SwModule, sub: usize, track: usize) ?[]const u8 {
    const idx = sub * sm.tracks() + track;
    if (idx >= sm.sequences.len) return null;
    return sm.sequences[idx];
}

/// The longest orderlist in this subtune, in ENTRIES — the matrix's row
/// count, and what the cursor clamps to.
pub fn rowCount(sm: *const swmod.SwModule, sub: usize) usize {
    var n: usize = 0;
    for (0..sm.tracks()) |t| {
        if (seqOf(sm, sub, t)) |s| n = @max(n, swmod.seqLen(s));
    }
    return @max(n, 1);
}

/// How many track columns fit; the rest scroll (`st.seq_scroll`).
pub fn visibleTracks(sm: *const swmod.SwModule, w: usize) usize {
    const room = if (w > POS_W + 4) (w - POS_W - 3) / CELL_W else 1;
    return @max(@min(room, sm.tracks()), 1);
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);

    const sm = st.swm orelse {
        c.putStr(3, 4, "(no SID song loaded)", theme.text_dim, theme.bg);
        c.putStr(3, 6, "load a .swm/.sws/.swt/.swq, or TAB back to the IT order list", theme.text_dim, theme.bg);
        footer(c, st);
        return;
    };

    // ---- the subtune line: the M6c leftover, finally on a screen -------
    const subs = sm.subtuneCount();
    const sub = @min(st.sub_view, subs -| 1);
    const on_sub = st.seq_on_subtune;
    c.putStr(3, 3, "SUBTUNE", theme.chan_hdr, theme.bg);
    const sfg = if (on_sub) theme.cursor_fg else if (subs > 1) theme.accent_hot else theme.text_dim;
    const sbg = if (on_sub) theme.cursor_bg else theme.bg;
    const pick = std.fmt.bufPrint(&buf, "{d}/{d}", .{ sub + 1, subs }) catch "";
    c.putRepeat(11, 3, pick.len + 4, ' ', sfg, sbg);
    c.put(11, 3, '\u{25c0}', sfg, sbg); // putStr is byte-wise: codepoints
    c.putStr(13, 3, pick, sfg, sbg); //     go through put(), never a literal
    c.put(13 + pick.len + 1, 3, '\u{25b6}', sfg, sbg);
    const info_x = 13 + pick.len + 4;
    const info = std.fmt.bufPrint(&buf, "{d} tracks  {d} patterns  {d}x multispeed", .{
        sm.tracks(), sm.patterns.len, sm.header.fspeed,
    }) catch "";
    c.putStr(info_x, 3, info, theme.text_dim, theme.bg);
    if (sub == st.swm_subtune and st.playing)
        c.putStr(info_x + info.len + 2, 3, "> PLAYING", theme.accent_pink, theme.bg);

    // ---- the matrix ----------------------------------------------------
    const n_vis = visibleTracks(sm, w);
    const first_trk = @min(st.seq_scroll, sm.tracks() - n_vis);
    var lbuf: [4]u8 = undefined;
    c.putStr(3, 5, "POS", theme.chan_hdr, theme.bg);
    for (0..n_vis) |i| {
        const trk = first_trk + i;
        const x = 3 + POS_W + i * CELL_W;
        const name = std.fmt.bufPrint(&lbuf, "{d}:{d}", .{ trk / 3 + 1, trk % 3 + 1 }) catch "?";
        c.putStr(x, 5, name, theme.sid_hdr, theme.bg);
    }

    const rows = rowCount(sm, sub);
    const visible = listHeight(h);
    var first: usize = 0;
    if (rows > visible and st.seq_pos > visible / 2)
        first = @min(st.seq_pos - visible / 2, rows - visible);

    for (0..visible) |i| {
        const pos = first + i;
        if (pos >= rows) break;
        const y = TOP + i;
        const on_cursor_row = pos == st.seq_pos;
        if (on_cursor_row)
            c.putRepeat(2, y, @min(POS_W + n_vis * CELL_W + 2, w -| 2), ' ', theme.text, theme.cursor_row_bg);
        const rbg = if (on_cursor_row) theme.cursor_row_bg else theme.bg;
        const num = std.fmt.bufPrint(&buf, "{d:0>3}", .{pos}) catch "";
        c.putStr(3, y, num, if (on_cursor_row) theme.rownum_beat else theme.rownum, rbg);

        for (0..n_vis) |col| {
            const trk = first_trk + col;
            const x = 3 + POS_W + col * CELL_W;
            const seq = seqOf(sm, sub, trk) orelse continue;
            const step = stepAt(seq, pos) orelse {
                c.putRepeat(x, y, 2, '\u{00b7}', theme.dots, rbg);
                continue;
            };
            // the playhead: the transport publishes a BYTE offset, so it
            // comes back through the same conversion a jump operand does
            const live = st.playing and sub == st.swm_subtune and
                swmod.seqEntryAt(seq, st.swm_seqs[trk]) == pos;
            const cur = on_cursor_row and trk == st.seq_track;
            const bg = if (cur)
                (if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink)
            else if (live)
                theme.playhead_sid_bg
            else
                rbg;
            var ebuf: [4]u8 = undefined;
            const txt = entryText(displayEntry(seq, step.entry), &ebuf);
            if (cur or live) c.putRepeat(x, y, CELL_W - 1, ' ', theme.text, bg);
            c.putStr(x, y, txt, if (cur) theme.cursor_fg else entryColor(step.entry), bg);
        }
    }
    widgets.scrollbar(c, 3 + POS_W + n_vis * CELL_W, TOP, visible, rows, visible, first);

    // ---- what the cell under the cursor IS -----------------------------
    const hint_y = h - 4;
    if (seqOf(sm, sub, st.seq_track)) |seq| {
        if (stepAt(seq, st.seq_pos)) |step| {
            c.putStr(3, hint_y, cellHint(step.entry), theme.text_dim, theme.bg);
        }
    }
    c.putStr(3, hint_y + 1, "read-only: LEFT/RIGHT pick the subtune, ENTER shows the pattern", theme.text_dim, theme.bg);
    footer(c, st);
}

/// The `pos`'th ENTRY of a sequence (not its `pos`'th byte — see
/// swmod.SeqIter).
pub fn stepAt(seq: []const u8, pos: usize) ?swmod.SeqStep {
    var it = swmod.SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |s| : (n += 1) {
        if (n == pos) return s;
    }
    return null;
}

/// One line saying what the highlighted entry does. Seq-FX are the whole
/// reason a SID orderlist is not a list of pattern numbers, and four
/// glyphs cannot carry "this transposes every following pattern".
pub fn cellHint(e: swmod.SeqEntry) []const u8 {
    return switch (e) {
        .pattern => "PATTERN - plays here, then the list advances",
        .transpose => "TRANSPOSE - semitones applied from the next pattern on ($90 = original)",
        .volume => "MAIN VOLUME - this chip's level, from the next row",
        .tempo => "TRACK TEMPO - frames per row for this track, from the next row",
        .separator => "SEPARATOR - a visual rule, does nothing to the sound",
        .end => "END - this track halts here (the others keep playing)",
        .jump => "JUMP - the orderlist loops to this position (U## = a subtune jump)",
    };
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.putRepeat(0, c.h - 2, c.w, '\u{2500}', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag = "[swm song: one orderlist per track - read-only]";
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, c.h - 1, tag, theme.text_dim, theme.header_bg);
}
