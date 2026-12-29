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
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const seqedit = @import("seqedit.zig");
const tempoedit = @import("tempoedit.zig");
const swmod = duet.sid.swmod;
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = HEAD_Y + 1; // header band + subtune line + gap + column head
const SUB_Y: usize = hud.BODY_TOP; // the subtune line (XXVIII A5: no rule above it)
const HEAD_Y: usize = SUB_Y + 2; // the column head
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
    return if (rows > TOP + 3) rows - TOP - 3 else 1; // two hint lines + the footer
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

/// A track's name on the page and in a receipt: `SW02`, and on two or more
/// SIDs the matrix's own `2:1`, chip and voice.
pub fn colLabel(sm: *const swmod.SwModule, trk: usize, buf: []u8) []const u8 {
    if (sm.chips() <= 1)
        return std.fmt.bufPrint(buf, "SW{d:0>2}", .{trk + 1}) catch "SW??";
    return std.fmt.bufPrint(buf, "{d}:{d}", .{
        trk / swmod.VOICES + 1, trk % swmod.VOICES + 1,
    }) catch "?:?";
}

/// How many tracks play a phrase on this row: what SHIFT+ENTER can open.
pub fn rowPhrases(sm: *const swmod.SwModule, sub: usize, row: usize) usize {
    var n: usize = 0;
    for (0..sm.tracks()) |t| {
        const s = stepAt(seqOf(sm, sub, t) orelse continue, row) orelse continue;
        if (s.entry == .pattern and @max(s.entry.pattern, 1) <= sm.patterns.len) n += 1;
    }
    return n;
}

/// How many track columns fit; the rest scroll (`st.seq_scroll`).
pub fn visibleTracks(sm: *const swmod.SwModule, w: usize) usize {
    const room = if (w > POS_W + 4) (w - POS_W - 3) / CELL_W else 1;
    return @max(@min(room, sm.tracks()), 1);
}

/// THE TEMPO PANE (s80): the song face's second zone, just past the
/// matrix's scrollbar. Absent when the width cannot hold it (a
/// 12-track .swq at 80 columns has ~13 free columns) — the entry keys
/// refuse by `st.tempo_pane_fits`, which the frame clamp derives from
/// exactly this pair of functions.
pub const PANE_W: usize = 17; // "TEMPO ◀ 01/3E ▶" and a margin
pub fn paneX(sm: *const swmod.SwModule, w: usize) usize {
    return 3 + POS_W + visibleTracks(sm, w) * CELL_W + 3;
}
pub fn paneFits(sm: *const swmod.SwModule, w: usize) bool {
    return paneX(sm, w) + PANE_W <= w;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);

    const sm = st.swm orelse {
        c.putStr(3, SUB_Y + 1, "(no SID song loaded)", theme.text_dim, theme.bg);
        c.putStr(3, SUB_Y + 3, "load a .swm/.sws/.swt/.swq, or TAB back to the IT order list", theme.text_dim, theme.bg);
        footer(c, st);
        return;
    };

    // ---- the subtune line: the M6c leftover, finally on a screen -------
    const subs = sm.subtuneCount();
    const sub = @min(st.sub_view, subs -| 1);
    const on_btn = st.seq_on_subtune and st.seq_sub_stop == .btn;
    const on_tmp = st.seq_on_subtune and st.seq_sub_stop == .tempo;
    const on_sub = st.seq_on_subtune and st.seq_sub_stop == .pick;
    c.putStr(3, SUB_Y, "SUBTUNE", theme.chan_hdr, theme.bg);
    const sfg = if (on_sub) theme.focus_fg else if (subs > 1) theme.accent_hot else theme.text_dim;
    const sbg = if (on_sub) theme.focus_bg else theme.bg;
    const pick = std.fmt.bufPrint(&buf, "{d}/{d}", .{ sub + 1, subs }) catch "";
    c.putRepeat(11, SUB_Y, pick.len + 4, ' ', sfg, sbg);
    c.put(11, SUB_Y, '\u{25c0}', sfg, sbg); // putStr is byte-wise: codepoints
    c.putStr(13, SUB_Y, pick, sfg, sbg); //     go through put(), never a literal
    c.put(13 + pick.len + 1, SUB_Y, '\u{25b6}', sfg, sbg);

    // THE BUTTON, the rack's own shape: `[LABEL]`, lit while it would do
    // something and dim while it would refuse — on a `.swt`/`.swq` it is
    // dim from birth, because SID-Wizard gives those formats ONE subtune
    // and the button is where a first-time user reads that.
    const bx = 13 + pick.len + 4;
    const can_add = subs < sm.subtuneCap();
    const bfg = if (on_btn) theme.focus_fg else if (can_add) theme.text_bright else theme.text_dim;
    const bbg = if (on_btn) theme.focus_bg else theme.button_bg;
    widgets.chip(c, bx, SUB_Y, "[" ++ BTN_LABEL ++ "]", bfg, bbg);

    // THE SUBTUNE'S TEMPO (s80) — the funktempo pair at the file's
    // tail, the tune's base tempo, one pair per subtune. A VALUE field
    // in the LSDJ mold: digits type it, SHIFT+arrows nudge, ENTER
    // flips single ↔ funktempo. It wears the seq-FX tempo colour —
    // the `t` cells in the matrix set the same fact per track.
    var pbuf: [16]u8 = undefined;
    const ptxt = tempoedit.pairText(st.tempo_pair_view, &pbuf);
    const tx = bx + BTN_LABEL.len + 4;
    const tfg = if (on_tmp) theme.focus_fg else theme.sid_hdr;
    const tbg = if (on_tmp) theme.focus_bg else theme.bg;
    c.putStr(tx, SUB_Y, ptxt, tfg, tbg);

    const info_x = tx + ptxt.len + 3;
    // the multispeed clause is the first thing to go when the window is
    // narrow: at 80 columns the button and the PLAYING chip come first
    const info = (if (w >= 100) std.fmt.bufPrint(&buf, "{d} tracks  {d} patterns  {d}x multispeed", .{
        sm.tracks(), sm.patternCount(), sm.header.fspeed,
    }) else std.fmt.bufPrint(&buf, "{d} tracks  {d} patterns", .{
        sm.tracks(), sm.patternCount(),
    })) catch "";
    c.putStr(info_x, SUB_Y, info, theme.text_dim, theme.bg);
    // ... and WHERE THE TRANSPORT IS. Split across subtunes the matrix
    // holds one set of orderlists and the tracks are in several, so the
    // marker says that instead of pointing at a row it cannot vouch for.
    if (st.playing and st.swm_split)
        c.putStr(info_x + info.len + 2, SUB_Y, "> SUBTUNES SPLIT", theme.sid_hdr, theme.bg)
    else if (sub == st.swm_subtune and st.playing)
        c.putStr(info_x + info.len + 2, SUB_Y, "> PLAYING", theme.accent_pink, theme.bg);

    // ---- the matrix ----------------------------------------------------
    const n_vis = visibleTracks(sm, w);
    const first_trk = @min(st.seq_scroll, sm.tracks() - n_vis);
    var lbuf: [4]u8 = undefined;
    c.putStr(3, HEAD_Y, "POS", theme.chan_hdr, theme.bg);
    for (0..n_vis) |i| {
        const trk = first_trk + i;
        const x = 3 + POS_W + i * CELL_W;
        const name = std.fmt.bufPrint(&lbuf, "{d}:{d}", .{ trk / 3 + 1, trk % 3 + 1 }) catch "?";
        c.putStr(x, HEAD_Y, name, theme.sid_hdr, theme.bg);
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
                    const vbg = theme.focus_bg;
                    c.putRepeat(x, y, CELL_W - 1, ' ', theme.focus_fg, vbg);
                    c.putRepeat(x, y, 2, '\u{00b7}', theme.focus_fg, vbg);
                } else c.putRepeat(x, y, 2, '\u{00b7}', theme.dots, rbg);
                continue;
            };
            // the playhead: the transport publishes a BYTE offset, so it
            // comes back through the same conversion a jump operand does
            const live = st.playing and sub == st.swm_subtune and
                swmod.seqEntryAt(seq, st.swm_seqs[trk]) == pos;
            const cur = on_cursor_row and trk == st.seq_track;
            const bg = if (cur)
                theme.focus_bg
            else if (live)
                theme.playhead_sid_bg
            else
                rbg;
            var ebuf: [4]u8 = undefined;
            const txt = entryText(displayEntry(seq, step.entry), &ebuf);
            if (cur or live) c.putRepeat(x, y, CELL_W - 1, ' ', theme.text, bg);
            c.putStr(x, y, txt, if (cur) theme.focus_fg else entryColor(step.entry), bg);
        }
    }
    widgets.scrollbar(c, 3 + POS_W + n_vis * CELL_W, TOP, visible, rows, visible, first);

    // ---- the tempo pane (s80): the second zone, beside the matrix ------
    if (paneFits(sm, w)) drawTempoPane(c, st, sm, w);

    // ---- what the cell under the cursor IS, and what the keys do ------
    const hint_y = h - 3;
    if (st.seq_on_tempo) {
        const v = tempoedit.view(st.tempo_view, st.tempo_ed.prog);
        c.putStr(3, hint_y, tempoedit.hint(v, st.tempo_ed.row, st.tempo_ed.on_sel), theme.text_dim, theme.bg);
        c.putStr(3, hint_y + 1, "LEFT/ESC back to the orderlist - the TEMPO up top is this subtune's default", theme.text_dim, theme.bg);
    } else if (on_tmp) {
        c.putStr(3, hint_y, "DEFAULT TEMPO - frames per row for this subtune, until an FX changes it", theme.text_dim, theme.bg);
        c.putStr(3, hint_y + 1, "digits type - SH+L/R +-1 - SH+UP/DN the 2nd - ENTER toggles FUNKTEMPO", theme.text_dim, theme.bg);
    } else if (on_btn) {
        c.putStr(3, hint_y, "NEW SUBTUNE - another set of orderlists, one per track, with its own tempo", theme.text_dim, theme.bg);
        c.putStr(3, hint_y + 1, subtuneBtnHint(sm, &buf), theme.text_dim, theme.bg);
    } else if (st.seq_on_subtune) {
        // ... and what PICKING one does, which since s77 is more than
        // look: the transport starts on whatever is shown here
        c.putStr(3, hint_y, std.fmt.bufPrint(&buf, "SUBTUNE - a set of orderlists, one per track - {s} plays the one shown here", .{st.key(.play_start)}) catch "SUBTUNE", theme.text_dim, theme.bg);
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

/// THE TEMPO PANE (s80): one tempo program at a time behind a
/// `TEMPO ◀ nn/3E ▶` selector — SID-Wizard's own presentation (its
/// `seltemp` walks 1..62 over a table where every program exists in
/// RAM). Row indices hex (addresses), tempos decimal (quantities —
/// the `t` cells one zone over type decimal too), the LAST row of a
/// program wearing the loop mark: the bit7 terminator IS the loop
/// point, so the mark is structure, not a row of its own.
fn drawTempoPane(c: *TextCanvas, st: *const hud.State, sm: *const swmod.SwModule, w: usize) void {
    const x = paneX(sm, w);
    const in_zone = st.seq_on_tempo;
    const ed = &st.tempo_ed;
    const v = tempoedit.view(st.tempo_view, ed.prog);
    var buf: [24]u8 = undefined;

    // the selector line, the subtune picker's look one row set over
    const on_sel = in_zone and ed.on_sel;
    const sfg = if (on_sel) theme.focus_fg else if (in_zone) theme.accent_hot else theme.sid_hdr;
    const sbg = if (on_sel) theme.focus_bg else theme.bg;
    c.putStr(x, HEAD_Y, "TEMPO", theme.chan_hdr, theme.bg);
    const pick = std.fmt.bufPrint(&buf, "{X:0>2}/{X:0>2}", .{ ed.prog, tempoedit.MAX_PROG }) catch "";
    c.putRepeat(x + 6, HEAD_Y, pick.len + 4, ' ', sfg, sbg);
    c.put(x + 6, HEAD_Y, '\u{25c0}', sfg, sbg); // putStr is byte-wise: codepoints
    c.putStr(x + 8, HEAD_Y, pick, sfg, sbg); //     go through put(), never a literal
    c.put(x + 8 + pick.len + 1, HEAD_Y, '\u{25b6}', sfg, sbg);

    // the rows + the append slot, scrolled around the cursor the way
    // the matrix is (derived each draw — dump-safe, nothing stored)
    const n = v.rows.len;
    const visible = listHeight(c.h);
    var first: usize = 0;
    if (n + 1 > visible and ed.row > visible / 2)
        first = @min(ed.row - visible / 2, n + 1 - visible);
    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const row = first + i;
        if (row > n) break; // n = the append slot, the last drawable
        const y = TOP + i;
        const cur = in_zone and !ed.on_sel and row == ed.row;
        const bg = if (cur)
            theme.focus_bg
        else
            theme.bg;
        if (cur) c.putRepeat(x, y, PANE_W - 3, ' ', theme.focus_fg, bg);
        const txt = tempoedit.rowText(v, row, &buf);
        const fg = if (cur) theme.focus_fg else if (row < n) theme.text_bright else theme.dots;
        c.putStr(x, y, txt, fg, bg);
        // the loop mark: « (JetBrains Mono has no ↺ — the GUI shot
        // catches a missing glyph as '?', the VI.3 lesson re-learned)
        if (row + 1 == n and v.terminated)
            c.put(x + 8, y, '\u{00ab}', if (cur) theme.focus_fg else theme.sid_hdr, bg);
    }

    // the gauge and the teachers, below the rows (guarded off the
    // hints). The « line exists because m64 had to ASK what the mark
    // was (second sitting) — a glyph the screen never explains is a
    // glyph the screen may not use.
    const gy = TOP + @min(n + 1, visible) + 1;
    if (gy + 1 < c.h - 3) {
        const gauge = std.fmt.bufPrint(&buf, "{d}/{d} bytes", .{
            st.tempo_view.len, swmod.tempoBudget(sm.chips()),
        }) catch "";
        c.putStr(x, gy, gauge, theme.text_dim, theme.bg);
        c.putStr(x, gy + 1, "FX $12/$15 launch", theme.text_dim, theme.bg);
        if (gy + 2 < c.h - 3) {
            c.put(x, gy + 2, '\u{00ab}', theme.sid_hdr, theme.bg);
            c.putStr(x + 2, gy + 2, "loops to row 00", theme.text_dim, theme.bg);
        }
    }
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
        // the ORDERLIST, not the cell. It names what the cell opens, and
        // the key that lists the rest.
        .pattern => "PHRASE  ENTER opens it  SHIFT+ENTER the whole ROW  ^P ALL commands",
        .transpose => "TRANSPOSE - semitones applied from the next pattern on ($90 = original)",
        .volume => "MAIN VOLUME - this chip's level, from the next row",
        .tempo => "TRACK TEMPO - frames per row for this track, from the next row",
        .separator => "SECTION MARK - SID-Wizard's separator: a labelled rule, no sound",
        .end => "END - this track halts here (the others keep playing)",
        .jump => |to| if (to & 0x80 != 0)
            "SUBTUNE JUMP - the track goes on in the subtune with this number"
        else
            "JUMP - the orderlist loops to this position",
    };
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    // NO CAPTION (m64, s77: *"one orderlist per track — that is
    // confusing, not helpful. we need not explain such things."*). The
    // matrix says it by being a matrix; a caption that describes the
    // shape of a screen you are already looking at is furniture. The one
    // key that lists the page's others is not (XXXIV.2b).
    hud.drawCommandsTag(c, "", 1 + st.keyHint().len, hud.drawTimeChip(c, st));
}
