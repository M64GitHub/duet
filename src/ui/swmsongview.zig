//! SWM SONG — the SID half of the arrange rung (TAB flips to it in
//! co-play). A `.swm` has ONE ORDERLIST PER TRACK, so where the IT face
//! is a single list this one is a MATRIX: a column per track, a row per
//! sequence position, ragged because each track ends or jumps on its own.
//!
//! EDITABLE since session 25 (I.1b): the keys live in `seqedit.zig`
//! (the movy-free reducer), the byte surgery in `swmod.seqReplace`, and
//! main.zig applies + records. This file draws, and owns `ctxFor` — the
//! ONE place the reducer's context is assembled, because a context
//! struct built in two places drifts (GOTCHAS, s24). The SUBTUNE
//! selector (the M6c leftover: `--subtune` worked, no key did) lives
//! here because a subtune IS a set of orderlists.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const seqedit = @import("seqedit.zig");
const swmod = @import("../sid/swmod.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = 7; // header (3) + subtune line + gap + column head
const POS_W: usize = 4; // "000 "
const CELL_W: usize = 5; // four glyphs + a gap

/// What the CREATE button says. A verb and its object, because the one
/// thing the subtune line does not otherwise show is that there can be
/// more of them.
pub const BTN_LABEL = "+ SUBTUNE";

pub fn listHeight(rows: usize) usize {
    // -4, not -3: the last list row used to share y with the hint line
    // (h-4), which hid the cursor exactly when END scrolled it to the
    // bottom — visible the day the matrix became editable (s25)
    return if (rows > TOP + 4) rows - TOP - 4 else 1;
}

/// Entry glyphs and the operand-as-row conversion live with the format
/// now (undo's history lines need them too); these names stay for the
/// draw code and the tests that grew up on them.
pub const entryText = swmod.entryText;
pub const displayEntry = swmod.displayEntry;

/// The reducer's world, assembled HERE and only here — the draw code's
/// hint line and main.zig's key dispatch must describe the same page,
/// which only holds when they ask the same function (the songview.ctxFor
/// rule). `next_unused` scans every track of the subtune: a pattern one
/// voice plays is not a fresh section for another.
pub fn ctxFor(sm: *const swmod.SwModule, sub: usize, track: usize) seqedit.Ctx {
    var placed = [_]bool{false} ** 128; // SW pattern numbers 1..127
    for (0..sm.tracks()) |trk| {
        const s = seqOf(sm, sub, trk) orelse continue;
        var it = swmod.SeqIter{ .seq = s };
        while (it.next()) |step| switch (step.entry) {
            .pattern => |p| placed[p & 0x7F] = true,
            else => {},
        };
    }
    var next_unused: ?u8 = null;
    var n: usize = 1;
    while (n <= sm.patterns.len and n < placed.len) : (n += 1) {
        if (!placed[n]) {
            next_unused = @intCast(n);
            break;
        }
    }
    const seq = seqOf(sm, sub, track) orelse &.{};
    return .{
        .n_entries = swmod.seqLen(seq),
        .max_pattern = @intCast(@min(sm.patterns.len, 0x7F)),
        .n_subtunes = sm.subtuneCount(),
        .next_unused = next_unused,
    };
}

fn entryColor(e: swmod.SeqEntry) theme.Rgb {
    return switch (e) {
        .empty => theme.dots, // `$00`: the empty slot, drawn as dots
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
    const on_btn = st.seq_on_subtune and st.seq_sub_btn;
    const on_sub = st.seq_on_subtune and !on_btn;
    c.putStr(3, 3, "SUBTUNE", theme.chan_hdr, theme.bg);
    const sfg = if (on_sub) theme.cursor_fg else if (subs > 1) theme.accent_hot else theme.text_dim;
    const sbg = if (on_sub) theme.cursor_bg else theme.bg;
    const pick = std.fmt.bufPrint(&buf, "{d}/{d}", .{ sub + 1, subs }) catch "";
    c.putRepeat(11, 3, pick.len + 4, ' ', sfg, sbg);
    c.put(11, 3, '\u{25c0}', sfg, sbg); // putStr is byte-wise: codepoints
    c.putStr(13, 3, pick, sfg, sbg); //     go through put(), never a literal
    c.put(13 + pick.len + 1, 3, '\u{25b6}', sfg, sbg);

    // THE BUTTON, the rack's own shape: `[LABEL]`, lit while it would do
    // something and dim while it would refuse — on a `.swt`/`.swq` it is
    // dim from birth, because SID-Wizard gives those formats ONE subtune
    // and the button is where a first-time user reads that.
    const bx = 13 + pick.len + 4;
    const can_add = subs < sm.subtuneCap();
    const bfg = if (on_btn) theme.cursor_fg else if (can_add) theme.text_bright else theme.text_dim;
    const bbg = if (on_btn) theme.cursor_bg else theme.header_bg;
    c.putStr(bx, 3, "[" ++ BTN_LABEL ++ "]", bfg, bbg);

    const info_x = bx + BTN_LABEL.len + 4;
    // the multispeed clause is the first thing to go when the window is
    // narrow: at 80 columns the button and the PLAYING chip come first
    const info = (if (w >= 100) std.fmt.bufPrint(&buf, "{d} tracks  {d} patterns  {d}x multispeed", .{
        sm.tracks(), sm.patternCount(), sm.header.fspeed,
    }) else std.fmt.bufPrint(&buf, "{d} tracks  {d} patterns", .{
        sm.tracks(), sm.patternCount(),
    })) catch "";
    c.putStr(info_x, 3, info, theme.text_dim, theme.bg);
    // ... and WHERE THE TRANSPORT IS. Split across subtunes the matrix
    // holds one set of orderlists and the tracks are in several, so the
    // marker says that instead of pointing at a row it cannot vouch for.
    if (st.playing and st.swm_split)
        c.putStr(info_x + info.len + 2, 3, "> SUBTUNES SPLIT", theme.sid_hdr, theme.bg)
    else if (sub == st.swm_subtune and st.playing)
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
        // the POSITION down the track, hex like the matrix cells (s48)
        const num = std.fmt.bufPrint(&buf, "{X:0>2}", .{pos}) catch "";
        c.putStr(3, y, num, if (on_cursor_row) theme.rownum_beat else theme.rownum, rbg);

        for (0..n_vis) |col| {
            const trk = first_trk + col;
            const x = 3 + POS_W + col * CELL_W;
            const seq = seqOf(sm, sub, trk) orelse continue;
            const step = stepAt(seq, pos) orelse {
                // past this track's ragged end — but the shared cursor
                // can still stand here, and a cursor you cannot see is
                // a key that "does nothing" (it refuses with a receipt)
                if (pos == st.seq_pos and trk == st.seq_track) {
                    const vbg = if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink;
                    c.putRepeat(x, y, CELL_W - 1, ' ', theme.cursor_fg, vbg);
                    c.putRepeat(x, y, 2, '\u{00b7}', theme.cursor_fg, vbg);
                } else c.putRepeat(x, y, 2, '\u{00b7}', theme.dots, rbg);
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

    // ---- what the cell under the cursor IS, and what the keys do ------
    const hint_y = h - 4;
    if (on_btn) {
        c.putStr(3, hint_y, "NEW SUBTUNE - another set of orderlists, one per track, with its own tempo", theme.text_dim, theme.bg);
        c.putStr(3, hint_y + 1, subtuneBtnHint(sm, &buf), theme.text_dim, theme.bg);
    } else if (st.seq_on_subtune) {
        // ... and what PICKING one does, which since s77 is more than
        // look: the transport starts on whatever is shown here
        c.putStr(3, hint_y, "SUBTUNE - a set of orderlists, one per track - F5 plays the one shown here", theme.text_dim, theme.bg);
        c.putStr(3, hint_y + 1, if (w >= 100)
            "SHIFT+LEFT/RIGHT pick it - LEFT/RIGHT walk to [+ SUBTUNE] - DOWN into the matrix"
        else
            "SH+LEFT/RIGHT pick it - LEFT/RIGHT to [+ SUBTUNE] - DOWN to the matrix", theme.text_dim, theme.bg);
    } else if (seqOf(sm, sub, st.seq_track)) |seq| {
        if (stepAt(seq, st.seq_pos)) |step| {
            // the END says which of the two terminators it is, since
            // that is the one fact its three letters do not carry
            c.putStr(3, hint_y, if (step.entry == .end and seqedit.atEnd(seq, st.seq_pos))
                "END - the row that ENDS this track (a JUMP is the other way to end one)"
            else
                cellHint(step.entry), theme.text_dim, theme.bg);
        } else {
            // PAST THE TRACK'S END this line was simply absent (s72):
            // the one cell where a first-time user has no idea what he
            // is standing on drew nothing at all about it.
            c.putStr(3, hint_y, "nothing here - this track is shorter than the one beside it", theme.text_dim, theme.bg);
        }
        const ctx = ctxFor(sm, sub, st.seq_track);
        c.putStr(3, hint_y + 1, seqedit.hint(seq, st.seq_pos, ctx, w, &buf), theme.text_dim, theme.bg);
    }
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

/// The button's second line: how to press it, or — when the format is
/// full — WHY it is dim, in SID-Wizard's own numbers. A cap that only
/// showed up as a refusal would teach nothing until you hit it.
pub fn subtuneBtnHint(sm: *const swmod.SwModule, buf: []u8) []const u8 {
    const cap = sm.subtuneCap();
    if (sm.subtuneCount() < cap)
        return "ENTER makes it - 'N' does the same - LEFT goes back to the subtunes";
    if (cap <= 1)
        return std.fmt.bufPrint(buf, "a {s} holds ONE subtune - SID-Wizard's own cap for {d} SIDs", .{
            sm.layout.ext, sm.chips(),
        }) catch "this format holds one subtune";
    return std.fmt.bufPrint(buf, "all {d} are here - a {s} holds no more, and that is SID-Wizard's cap", .{
        cap, sm.layout.ext,
    }) catch "every subtune this format holds is here";
}

/// One line saying what the highlighted entry does. Seq-FX are the whole
/// reason a SID orderlist is not a list of pattern numbers, and four
/// glyphs cannot carry "this transposes every following pattern".
pub fn cellHint(e: swmod.SeqEntry) []const u8 {
    return switch (e) {
        .empty => "$00 - what lies AFTER a track's end; not a value a song carries",
        // WHAT A PHRASE CELL IS was the one line here that taught
        // nothing (m64, s75: *"not helpful"*) — every cell in the column
        // plays and then the list advances, so the sentence described
        // the ORDERLIST, not the cell. It names the two keys that are
        // actually reachable from here instead, and `^P` is the one
        // that puts a seq-FX on a row that already holds a phrase.
        .pattern => "PHRASE - SHIFT+ENTER opens the whole ROW; ^P lists TRANSPOSE, VOLUME, TEMPO",
        .transpose => "TRANSPOSE - semitones applied from the next pattern on ($90 = original)",
        .volume => "MAIN VOLUME - this chip's level, from the next row",
        .tempo => "TRACK TEMPO - frames per row for this track, from the next row",
        .separator => "SECTION MARK - SID-Wizard's separator: a labelled rule, no sound",
        .end => "END - this track halts here (the others keep playing)",
        .jump => "JUMP - the orderlist loops to this position (U## = a subtune jump)",
    };
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.putRepeat(0, c.h - 2, c.w, '\u{2500}', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    // NO FOOTER TAG (m64, s77: *"one orderlist per track — that is
    // confusing, not helpful. we need not explain such things."*). The
    // matrix says it by being a matrix; a caption that describes the
    // shape of a screen you are already looking at is furniture.
    _ = hud.drawTimeChip(c, st);
}
