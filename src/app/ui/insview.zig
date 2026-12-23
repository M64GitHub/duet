//! Instrument mode (M6a) — unified instrument list (IT + SID-Wizard) on
//! the left, themed detail view on the right. SID instruments show their
//! full SW anatomy: header parameters + the three table programs laid
//! out like SID-Wizard's editor columns, with gate-off pointer markers.
//!
//! The detail pane holds TWO EDITORS behind one cursor — the SWI editor
//! (session 15) and the sample editor (session 16) — and which one the
//! keys reach is decided by what the rack names, never by a mode.
//!
//! Verified headless via `--dump-screen --page ins|swi|smp` (text layer)
//! and `--shot` (the sample editor's waveform is pixels: `--page smp
//! --shot N out.png` draws a synthesized sample through the same code).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const itf = duet.it.format;
const swinst = duet.sid.swinst;
const swexport = duet.sid.swexport;
const swiedit = @import("swiedit.zig");
const chordedit = @import("chordedit.zig");
const insimport = @import("insimport.zig");
const screens = @import("screens.zig");
const swmod = duet.sid.swmod;
const smpedit = @import("smpedit.zig");
const insedit = @import("insedit.zig");
const dustm = duet.sid.dust; // DUST (XIII.b) — the patch bank
const duskm = duet.sid.dusk; // DUSK (XIV) — the K## bank
const duskedit = @import("duskedit.zig"); // ... and its faces
const sidrig = duet.sid.rig; // ... and MAX_DUST, for the slot selector
const dustedit = @import("dustedit.zig"); // ... and its faces
const fm = duet.sid.fm; // XXX.2b — the FM face reads its operator count
const envedit = @import("envedit.zig");
const canvas = @import("canvas.zig");
const TextCanvas = canvas.TextCanvas;
const Rgb = theme.Rgb;

const LIST_W: usize = 22; // list pane incl. margin

/// A list row's name, cut to the column WITH A MARK that says so (s123:
/// `P02 bounce-voices-p0` read as the whole name; the detail pane's NAME
/// row has the rest).
fn putListName(c: *TextCanvas, y: usize, nm: []const u8, fg: Rgb, bg: Rgb) void {
    const room = LIST_W - 6;
    if (nm.len <= room) {
        c.putStr(5, y, nm, fg, bg);
        return;
    }
    c.putStr(5, y, nm[0 .. room - 1], fg, bg);
    c.put(5 + room - 1, y, 0x2026, theme.text_dim, bg); // …
}
/// What an untouched slot says: NOTHING (XXVIII A3, m64: *"writing
/// "empty" there is totally useless. should be blank then"*). The slot
/// number alone, in the furniture colour (`blankTag`), so a rack of
/// unused slots reads as a ruled page and a named one stands out.
const EMPTY_ROW: []const u8 = "";
const DETAIL_X: usize = LIST_W + 3;
pub const LIST_TOP: usize = hud.BODY_TOP + 1; // first list row (below the header band + pane title)

/// The button block's own rows come off the bottom of the list (s45:
/// four buttons no longer fit one 22-column row, so the count is a
/// function of the MODE, not a constant — [IT] draws two buttons and
/// keeps its row).
pub fn listHeight(h: usize, st: *const hud.State) usize {
    const btn = st.rackBtnRows(LIST_W - 1);
    const chrome = LIST_TOP + hud.FOOT_ROWS + btn;
    return if (h > chrome) h - chrome else 1;
}

// ---------------------------------------------- XVIII.h THE PANE SCROLL
//
// m64, after the scope band took rows off the bottom: *"the instrument
// details pages are not aware that the screen height changed ... when
// the cursor would go out of screen that should just scroll the whole
// content ... no input table or field needs to know anything, just the
// cursor position tells when to scroll."*
//
// So nothing on a detail page knows. The pane is drawn into a canvas
// `det_scroll` rows TALLER than the room it has (`viewScroll`), which
// lands the whole layout that much higher and leaves the face's own
// bottom-anchored rows exactly where they were. Where the cursor IS
// comes from watching a measuring draw (`canvas.CursorProbe`), so the
// rule below is the only thing that had to be written down — and it is
// pure, which makes it a test rather than a guess.

/// The first row the detail pane owns: the face strip / title row. The
/// page header above it never scrolls.
pub const DETAIL_TOP: usize = hud.BODY_TOP;
/// ... and what it keeps at the bottom: the face's own hint line and the
/// footer bar (XXVIII A5 took the page hairline out). s115 shortened the pane precisely
/// so the hint you are dialing against stays on screen; scrolling it
/// away would give that back.
pub const DETAIL_TAIL: usize = 2;
/// m64: *"when ie 4 lines before it would go out of screen ... it
/// would already scroll"* — the cursor is never parked on the edge.
pub const DETAIL_MARGIN: usize = 4;

/// How many rows of BODY the pane shows at this height.
pub fn detailRows(h: usize) usize {
    return (h -| DETAIL_TAIL) -| DETAIL_TOP;
}

/// WHERE THE PANE MAY STAND, given a cursor on content row `cur` and
/// content reaching row `reach` — the whole rule, and pure.
///
/// It answers with a WINDOW and clamps into it rather than moving by
/// steps: two absolute edges applied in turn can each undo the other
/// and the pane flips between two positions forever. The margin gives
/// way on a short pane for the same reason (it may never ask for more
/// than half the window).
///
/// m64 wanted both ends: *"we can scroll down completely and scroll
/// back up completely"*. Up is free — the top edge is a hard 0. Down
/// needed the `reach` term: a card's last rows are usually TEXT under
/// the last field, and a rule that only ever showed `cur + margin`
/// would leave them one row out of sight for good. So when the content
/// ends within reach of the cursor, the END is what the window is
/// aimed at; when it does not (a long table), the plain margin is.
pub fn followDetail(cur: usize, reach: usize, h: usize) usize {
    const rows = detailRows(h);
    if (rows == 0) return 0;
    // `usize`, explicitly: @min narrows its result to the width of the
    // smaller operand's range, and `2 * m` then overflows a u3 in
    // Debug (GOTCHAS § Zig 0.15 — the @min-narrowing family)
    const m: usize = @min(DETAIL_MARGIN, (rows - 1) / 2);
    // the row that has to reach the BOTTOM of the window: the cursor
    // plus m64's margin — or the content's LAST row when the tail is
    // close enough to come up whole, which is his "scroll down
    // completely" (a card's last lines are text under the last field,
    // and a margin alone would leave them one row out of sight for
    // good). A long table is nowhere near its end, so it keeps the
    // plain margin.
    var want = cur + m;
    if (reach > want and reach <= cur + 2 * m) want = reach;
    const need = (want + 1) -| (DETAIL_TOP + rows);
    // ... against two ceilings: the cursor keeps its own margin from
    // the TOP of the window, and the pane never walks past its last
    // row of content into empty space
    const keep = cur -| (DETAIL_TOP + m);
    const end = (reach + 1) -| (DETAIL_TOP + rows);
    return @min(need, @min(keep, end));
}

/// THE TWO NUMBERS THE PANE NEEDS, read off a draw that stores nothing:
/// which row the cursor block landed on, and how far down the content
/// reaches. Runs once a frame before the real draw, so the scroll the
/// window uses and the picture in it are the same frame's — a
/// `--dump-screen` of one frame shows what a session would.
pub fn followDetailScroll(st: *hud.State, cw: usize, h: usize) void {
    if (st.page() != .instruments or cw == 0 or h <= DETAIL_TOP + DETAIL_TAIL) {
        st.det_scroll = 0;
        st.det_reach = 0;
        return;
    }
    // the layout space the REAL draw will use, seeded with the scroll
    // already in hand: a face whose cursor row does not move with the
    // pane (all of them but the two that bottom-anchor a panel) is
    // exact on the first pass, and the rest settle on the next frame
    // THE PANE'S OWN HEIGHT, never the scrolled one. A face that hangs
    // its block off the bottom (the sample grid, the mod face's
    // resolution panel) moves with whatever it is handed, so measuring
    // it in a taller space would say it does not fit — and it always
    // does, since the scroll leaves the bottom rows exactly where they
    // were. Measured at `h` it reports the truth, which also makes
    // this answer a pure function of the page and not of itself.
    var probe = canvas.CursorProbe{ .a = theme.accent_pink, .b = theme.focus_bg };
    var mc = canvas.TextCanvas.measure(cw, h, &probe);
    drawDetail(&mc, st);
    st.det_reach = @max(probe.reach, DETAIL_TOP);
    // NO CURSOR ON THIS PANE (the rack has it, or the list's button
    // card is up): there is nothing to follow, so the pane shows its
    // top — the answer that is never surprising
    if (!probe.seen) {
        st.det_scroll = 0;
        return;
    }
    // the cursor can be a BLOCK several rows tall (a name field's
    // caret, a chip): its LAST row is the edge it would fall off
    st.det_scroll = followDetail(probe.bot, st.det_reach, h);
}

// ------------------------------------------------- THE IMPORT's picker

/// The popup's width and how many instrument rows it can show. Both
/// halves of the reducer's `move()` need the row count, so the key
/// handler asks for it too — one function, no drifting constant.
pub const IMPORT_W: usize = 62;

/// Columns the sample kind's RIDES ALONG line has between its label and
/// the frame's right edge — the sentence is written into a buffer this
/// wide, so it cannot outgrow its box (the s43 `DESC_ROOM` rule).
pub const RIDES_W: usize = IMPORT_W - 19;

/// ... and what the subtitle has before it would reach the OCT chip.
pub const SUB_W: usize = IMPORT_W - 18;

/// "1 sample", "2 samples" — a one-entry module is a real case here
/// (half the corpus), and a subtitle that miscounts reads as a bug.
fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

pub fn importVisible(ch: usize) usize {
    const max_vis = ch -| 9; // frame + title + subtitle + switch + hint
    return @max(@min(max_vis, 16), 3);
}

/// THE IMPORT (s45, two kinds since V.3): another module's parts, as a
/// list. The FRAME, the movement, the audition and the ESC are one
/// thing; what a ROW is and what the bottom line says fork on the
/// source, because that is the only place the two kinds differ.
pub fn drawImportPopup(c: *TextCanvas, st: *const hud.State) void {
    if (!st.import_popup) return;
    const src = st.import_src orelse return;
    const n = src.count();
    const vis = @min(@max(n, 1), importVisible(c.h));
    const h = vis + 6;
    const w = IMPORT_W;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;

    var tbuf: [80]u8 = undefined;
    const title = std.fmt.bufPrint(&tbuf, " IMPORT FROM {s} ", .{
        st.import_name[0..@min(st.import_name.len, 40)],
    }) catch " IMPORT ";
    widgets.frame(c, x0, y0, w, h, title);

    var buf: [96]u8 = undefined;
    const sub = switch (src) {
        .swm => |m| std.fmt.bufPrint(&buf, "{d} instruments  {d} chords  {d}SID", .{
            n, chordedit.count(m.chords), m.chips(),
        }) catch "",
        // the instrument count is the cue for what this list does NOT
        // reach yet: an I## is a note map over these samples
        .it => |m| std.fmt.bufPrint(&buf, "{d} sample{s}  {d} instrument{s}  \"{s}\"", .{
            n,                               plural(n),
            m.instrumentCount(),             plural(m.instrumentCount()),
            m.name[0..@min(m.name.len, 24)],
        }) catch "",
        // s107: the project's two banks in one list, D rows first —
        // the split says what is in it before you scroll. A family
        // with no INSTANCE is not in the list at all (the arms law),
        // so it is not named either: "0 DUST" would be a number about
        // a road this session does not have.
        .zon => |z| blk: {
            var nd: usize = 0;
            for (z.rows[0..z.rows_len]) |ref| {
                if (ref.fam == .dust) nd += 1;
            }
            const nk = n - nd;
            const head = std.fmt.bufPrint(&buf, "{d} patch{s}", .{
                n, @as([]const u8, if (n == 1) "" else "es"),
            }) catch "";
            var at = head.len;
            if (nd > 0) {
                const s = std.fmt.bufPrint(buf[at..], "  {d} DUST", .{nd}) catch "";
                at += s.len;
            }
            if (nk > 0) {
                const s = std.fmt.bufPrint(buf[at..], "  {d} DUSK", .{nk}) catch "";
                at += s.len;
            }
            break :blk buf[0..at];
        },
    };
    c.putStr(x0 + 3, y0 + 1, sub[0..@min(sub.len, SUB_W)], theme.text_dim, theme.bg);
    // the audition's octave, the file dialog's own chip in the same row
    // position — `[` and `]` move it (s46), so the keys are named right
    // beside it. Written `[/]` and not the pattern footer's `[ ]`
    // because THIS popup already uses `[ ]`/`[x]` for the +CHORDS
    // switch, and one glyph pair cannot mean two things in one box.
    // Patch rows audition nothing (s107), so the chip would name keys
    // that do nothing — it stays off the frame there.
    if (src != .zon) {
        var obuf: [8]u8 = undefined;
        c.putStr(x0 + w - 14, y0 + 1, "[/]", theme.text_dim, theme.bg);
        c.putStr(x0 + w - 10, y0 + 1, "OCT", theme.text_dim, theme.bg);
        c.putStr(x0 + w - 6, y0 + 1, std.fmt.bufPrint(&obuf, "{d}", .{st.jam_octave}) catch "?", theme.accent, theme.bg);
    }

    const scroll = @min(st.import.scroll, n -| vis);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = scroll + i;
        if (idx >= n) break;
        const y = y0 + 2 + i;
        const on = idx == st.import.sel;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        switch (src) {
            .swm => |m| drawImportInsRow(c, m, idx, x0, y, on, fg, bg),
            .it => |m| drawImportSmpRow(c, m, idx, x0, y, on, fg, bg, false),
            .zon => |z| drawImportPatchRow(c, z, idx, x0, y, on, fg, bg),
        }
    }
    widgets.scrollbar(c, x0 + w - 2, y0 + 2, vis, n, vis, scroll);

    // the bottom line: the SWM kind's one switch, or — since a sample
    // has nothing to switch — the selected sample's own anatomy, which
    // is the same sentence read the other way: THIS all rides along
    const sw_y = y0 + h - 3;
    switch (src) {
        .swm => {
            // the switch, on its own row so it reads as state, not a hint
            const on_ch = st.import.with_chords;
            const box = if (on_ch) "[x] +CHORDS" else "[ ] +CHORDS";
            c.putStr(x0 + 3, sw_y, box, if (on_ch) theme.accent else theme.text_dim, theme.bg);
            c.putStr(x0 + 16, sw_y, if (on_ch)
                "the chord it arps comes too  (c toggles)"
            else
                "c brings the chord it arps along", theme.text_dim, theme.bg);
        },
        .it => |m| {
            if (st.import.sel < m.samples.len) {
                const s = &m.samples[st.import.sel];
                c.putStr(x0 + 3, sw_y, "COMES WITH:", theme.accent, theme.bg);
                c.putStr(x0 + 16, sw_y, importRides(s, buf[0..RIDES_W]), theme.text_dim, theme.bg);
            }
        },
        // s107: the same sentence for a patch — what ENTER will drag
        // along (the wavetable), or that it cannot and will refuse
        .zon => |z| {
            if (st.import.sel < z.rows_len) {
                const r = insimport.patchRow(z, st.import.sel);
                c.putStr(x0 + 3, sw_y, "COMES WITH:", theme.accent, theme.bg);
                var rb: [96]u8 = undefined;
                var cue: []const u8 = undefined;
                var warm = false;
                switch (r.fam) {
                    .dust => cue = "everything - a D## patch is self-contained",
                    .dusk => if (r.sample == 0) {
                        cue = "the built-in morph table - no sample needed";
                    } else if (r.smp_ok) {
                        const snm = if (r.smp_name.len > 0) r.smp_name else "(unnamed)";
                        cue = std.fmt.bufPrint(&rb, "wavetable {s} - {d} KB into a free P## slot", .{
                            snm[0..@min(snm.len, 15)], r.smp_kb,
                        }) catch "the wavetable, into a free P## slot";
                        warm = true;
                    } else {
                        cue = std.fmt.bufPrint(&rb, "NOTHING - sample {X:0>2} is not in the source's .it", .{
                            r.sample,
                        }) catch "NOTHING - the wavetable is missing";
                        warm = true;
                    },
                }
                c.putStr(x0 + 16, sw_y, cue[0..@min(cue.len, RIDES_W)], if (warm) theme.accent_hot else theme.text_dim, theme.bg);
            }
        },
    }

    const hint: []const u8 = if (src == .zon)
        " ENTER imports  ESC "
    else
        " SPACE plays  ENTER imports  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

// ------------------------------------------------- +I##'s SEED picker

/// THE SEED PICKER (the VIII refinements, m64): *"when the button is
/// pressed, a picker for all loaded samples is presented. The user
/// selects one sample from the picker, and then the new instrument is
/// seeded with the sample the user chose."*
///
/// It borrows THE IMPORT's frame, its rows and its keys on purpose — the
/// gesture is the same one (walk a list of samples, SPACE to hear it,
/// ENTER to take it), and s46's uniformity ruling is that hands which
/// learned one list must not have to learn a second. What differs is
/// where the samples come from: these are OURS, so there is no source
/// module, no lifetime race and nothing to free.
pub fn drawSeedPopup(c: *TextCanvas, st: *const hud.State) void {
    if (!st.seed_popup) return;
    const m = st.module orelse return;
    var slot_buf: [itf.SAMPLES_MAX]u16 = undefined;
    const slots = st.pcmSlots(&slot_buf);
    const n = slots.len;
    if (n == 0) return;
    const vis = @min(n, importVisible(c.h));
    const h = vis + 6;
    const w = IMPORT_W;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;

    // the TARGET is the first empty slot — the button's own rule, said
    // in the title so the number is on screen before you commit to it
    const dest = m.firstBlankInstrument() orelse 0;
    var tbuf: [64]u8 = undefined;
    widgets.frame(c, x0, y0, w, h, std.fmt.bufPrint(&tbuf, " NEW INSTRUMENT I{X:0>2} ", .{dest + 1}) catch " NEW INSTRUMENT ");

    var buf: [96]u8 = undefined;
    // 44 columns is what SUB_W leaves before the octave chip, and a
    // three-figure count still fits it (the s43 DESC_ROOM rule: write
    // the sentence to fit the box, do not trust it to)
    const sub = std.fmt.bufPrint(&buf, "{d} sample{s} - pick what every key plays", .{
        n, plural(n),
    }) catch "";
    c.putStr(x0 + 3, y0 + 1, sub[0..@min(sub.len, SUB_W)], theme.text_dim, theme.bg);
    var obuf: [8]u8 = undefined;
    c.putStr(x0 + w - 14, y0 + 1, "[/]", theme.text_dim, theme.bg);
    c.putStr(x0 + w - 10, y0 + 1, "OCT", theme.text_dim, theme.bg);
    c.putStr(x0 + w - 6, y0 + 1, std.fmt.bufPrint(&obuf, "{d}", .{st.jam_octave}) catch "?", theme.accent, theme.bg);

    const sel = @min(st.seed.sel, n - 1);
    const scroll = @min(st.seed.scroll, n -| vis);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = scroll + i;
        if (idx >= n) break;
        const y = y0 + 2 + i;
        const on = idx == sel;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        drawImportSmpRow(c, m, slots[idx], x0, y, on, fg, bg, true);
    }
    widgets.scrollbar(c, x0 + w - 2, y0 + 2, vis, n, vis, scroll);

    // ... and the same anatomy line the import picker ends on, because
    // it answers the same question: what am I about to take
    if (sel < n) {
        const s = &m.samples[slots[sel]];
        c.putStr(x0 + 3, y0 + h - 3, "SEEDS WITH:", theme.accent, theme.bg);
        c.putStr(x0 + 16, y0 + h - 3, importRides(s, buf[0..RIDES_W]), theme.text_dim, theme.bg);
    }

    const hint = " SPACE plays  ENTER seeds  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

fn drawImportInsRow(
    c: *TextCanvas,
    m: *const swmod.SwModule,
    idx: usize,
    x0: usize,
    y: usize,
    on: bool,
    fg: Rgb,
    bg: Rgb,
) void {
    var buf: [96]u8 = undefined;
    const r = insimport.row(m, idx);
    const tag = std.fmt.bufPrint(&buf, " {X:0>2} ", .{r.num}) catch " ?? ";
    c.putStr(x0 + 2, y, tag, if (on) fg else theme.sid_hdr, bg);
    c.putStr(x0 + 6, y, r.name[0..@min(r.name.len, 8)], fg, bg);
    const size = std.fmt.bufPrint(&buf, "{d:>3}B", .{r.size}) catch "";
    c.putStr(x0 + 16, y, size, if (on) fg else theme.text_dim, bg);
    // the chord cue: what rides along, and what is only a byte
    if (r.chord) |ch| {
        // the chord NUMBER is an address (hex, s50); the note count
        // beside it is a quantity and keeps base 10
        const cue = if (r.chord_len > 0)
            std.fmt.bufPrint(&buf, "arps chord {X:0>2} ({d} notes)", .{ ch, r.chord_len }) catch ""
        else
            std.fmt.bufPrint(&buf, "arps chord {X:0>2} - empty there", .{ch}) catch "";
        // the same colour the SWI editor paints a $7F arp cell in:
        // it is the same fact, seen from the other side
        c.putStr(x0 + 22, y, cue, if (on) fg else if (r.chord_len > 0)
            theme.accent_hot
        else
            theme.text_dim, bg);
    }
}

/// A sample's line: name, what it costs, how it is tuned, how wide —
/// and the LOOP flags in the hot colour, because a looping sample is
/// the one whose import you are most likely to be reaching for.
fn drawImportSmpRow(
    c: *TextCanvas,
    m: *const itf.Module,
    idx: usize,
    x0: usize,
    y: usize,
    on: bool,
    fg: Rgb,
    bg: Rgb,
    /// What the number means HERE. THE IMPORT's rows are another file's
    /// slots, so a bare `05` is right there — nothing on this screen
    /// wears that number. The seed picker's rows are OUR OWN samples,
    /// and `P05` is the address the rack, the grid and the ins column
    /// all print, so it says so.
    tagged: bool,
) void {
    var buf: [96]u8 = undefined;
    const r = insimport.smpRow(m, idx);
    const tag = if (tagged)
        (std.fmt.bufPrint(&buf, "P{X:0>2} ", .{r.num}) catch "P?? ")
    else
        (std.fmt.bufPrint(&buf, " {X:0>2} ", .{r.num}) catch " ?? ");
    c.putStr(x0 + 2, y, tag, if (on) fg else theme.vol_col, bg);
    c.putStr(x0 + 6, y, r.name[0..@min(r.name.len, 15)], fg, bg);
    if (r.empty) {
        // a named slot with no PCM: the liner-note habit every second
        // .it on disk has. It is not importable and says so here
        c.putStr(x0 + 22, y, "- no PCM -", if (on) fg else theme.text_dim, bg);
        return;
    }
    const size = std.fmt.bufPrint(&buf, "{d:>4} KB", .{r.kb}) catch "";
    c.putStr(x0 + 22, y, size, if (on) fg else theme.text_dim, bg);
    const tune = std.fmt.bufPrint(&buf, "{d:>5} Hz {s}", .{
        r.rate, @as([]const u8, if (r.stereo) "st" else "  "),
    }) catch "";
    c.putStr(x0 + 31, y, tune, if (on) fg else theme.text_dim, bg);
    var lb: [12]u8 = undefined;
    var ln: usize = 0;
    if (r.loop) {
        @memcpy(lb[ln..][0..4], "loop");
        ln += 4;
    }
    if (r.sus) {
        if (ln > 0) {
            lb[ln] = '+';
            ln += 1;
        }
        @memcpy(lb[ln..][0..3], "sus");
        ln += 3;
    }
    if (ln > 0)
        c.putStr(x0 + 45, y, lb[0..ln], if (on) fg else theme.accent_hot, bg);
    if (r.vib)
        c.putStr(x0 + 54, y, "vib", if (on) fg else theme.accent_hot, bg);
}

/// A patch's line (s107): bank letter + number — the letter IS half
/// the address here, two banks share one list — the name, and for a
/// K## the wavetable cue: what rides along, in the hot colour (the
/// chord cue's rule: the thing that travels is the thing to see), or
/// that the source cannot supply it.
fn drawImportPatchRow(
    c: *TextCanvas,
    z: *const insimport.ZonSrc,
    idx: usize,
    x0: usize,
    y: usize,
    on: bool,
    fg: Rgb,
    bg: Rgb,
) void {
    var buf: [96]u8 = undefined;
    const r = insimport.patchRow(z, idx);
    const tag = std.fmt.bufPrint(&buf, "{c}{X:0>2} ", .{ r.fam.letter(), r.num }) catch "??? ";
    c.putStr(x0 + 2, y, tag, if (on) fg else theme.sid_hdr, bg);
    c.putStr(x0 + 6, y, r.name[0..@min(r.name.len, 15)], fg, bg);
    switch (r.fam) {
        .dust => c.putStr(x0 + 22, y, "SID patch", if (on) fg else theme.text_dim, bg),
        .dusk => if (r.sample == 0) {
            c.putStr(x0 + 22, y, "built-in table", if (on) fg else theme.text_dim, bg);
        } else if (r.smp_ok) {
            const snm = if (r.smp_name.len > 0) r.smp_name else "(unnamed)";
            const cue = std.fmt.bufPrint(&buf, "+ wavetable {s} {d} KB", .{
                snm[0..@min(snm.len, 15)], r.smp_kb,
            }) catch "+ wavetable";
            c.putStr(x0 + 22, y, cue[0..@min(cue.len, 36)], if (on) fg else theme.accent_hot, bg);
        } else {
            const cue = std.fmt.bufPrint(&buf, "wavetable {X:0>2} MISSING", .{r.sample}) catch "wavetable MISSING";
            c.putStr(x0 + 22, y, cue, if (on) fg else theme.accent_hot, bg);
        },
    }
}

/// The bottom line for a sample: everything self-contained that the
/// copy carries, in the sample editor's own words. `buf` is sized to
/// the room the row has, so the line DEGRADES BY WIDTH — a clause that
/// does not fit is simply not written, leading facts first (the s40
/// rule, applied to a sentence instead of a layout).
fn importRides(s: *const itf.Sample, buf: []u8) []const u8 {
    var n: usize = 0;
    const put = struct {
        fn f(b: []u8, at: usize, comptime fs: []const u8, args: anytype) ?usize {
            const w = std.fmt.bufPrint(b[at..], fs, args) catch return null;
            return at + w.len;
        }
    }.f;
    n = put(buf, n, "C5 {d} Hz  vol {d}/64", .{ s.c5speed, s.vol }) orelse return buf[0..n];
    if (s.flags.loop) n = put(buf, n, "  loop {d}-{d}{s}", .{
        s.loop_begin,                                           s.loop_end,
        @as([]const u8, if (s.flags.pingpong) " bidi" else ""),
    }) orelse return buf[0..n];
    if (s.flags.sustain)
        n = put(buf, n, "  sus {d}-{d}", .{ s.sus_begin, s.sus_end }) orelse return buf[0..n];
    if (s.vib_depth > 0)
        n = put(buf, n, "  vib d{d} s{d}", .{ s.vib_depth, s.vib_speed }) orelse return buf[0..n];
    return buf[0..n];
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);

    // ---- left pane: ONE SECTION of the rack (M27) --------------------
    // The list stopped being the concatenation of all four kinds: with
    // every slot preallocated that would be ~580 rows of mostly
    // nothing, so each kind is its own PAGE and TAB cycles them. The
    // INDEX is unchanged — `ins_sel` still runs over the whole
    // concatenated space — only the window moved.
    const sec = st.rackSec();
    const start = st.rackStart();
    const total = st.rackEnd();
    const it_ins = st.itInsCount();
    const it_smp = st.itSmpCount();
    // The SID half of the rack has a CEILING that is not its own: the
    // chip count picks the export format, and each extra chip costs the
    // C64 memory, so the pool's cap drops 36/29/26/22. Name it on the
    // title while it is being approached, and say it in the rack's own
    // colour once it is over — the load receipt says the same thing, and
    // this is the line that keeps saying it.
    const chips = @max(st.rig.activeCount(), 1);
    const cap = swexport.instCap(chips);
    // the CONTENT, not the address space (VIII.3b): all 36 S## slots
    // exist in every session, and only the filled ones can be over a cap
    const pool_used = st.poolUsed();
    const over = pool_used > cap;
    // THE SECTION'S OWN TITLE (M27): which kind, how many of its slots
    // hold something, and how far the list is opened — `used/shown`,
    // both hex like every other address on this screen.
    const sec_name: []const u8 = switch (sec) {
        .iti => "I## INSTRUMENTS",
        .smp => "P## SAMPLES",
        .pool => "S## SID POOL",
        .bank => "W## SWM BANK",
        .dust => "D## PATCHES",
        .dusk => "K## PATCHES",
    };
    const label = if (over and sec == .pool)
        std.fmt.bufPrint(&buf, "{s} {X:0>2}>{X:0>2}", .{ sec_name, st.secUsed(sec), cap }) catch sec_name
    else
        std.fmt.bufPrint(&buf, "{s} {X:0>2}/{X:0>2}", .{
            sec_name, st.secUsed(sec), st.secShown(sec),
        }) catch sec_name;
    c.putStr(1, LIST_TOP - 1, label[0..@min(label.len, LIST_W - 1)], if (over and sec == .pool) theme.accent_pink else theme.chan_hdr, theme.bg);
    c.putRepeat(1, LIST_TOP - 1, 0, ' ', theme.text, theme.bg);

    const vis = listHeight(h, st);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = start + st.ins_scroll + i;
        if (idx >= total) break;
        const y = LIST_TOP + i;
        const selected = idx == st.ins_sel;
        // the rack's block stops breathing when the cursor has moved
        // into the editor: one glance says which half the keys reach
        const bg = if (selected)
            (if (st.ins_focus == .rack) theme.focus_bg else theme.chosen_bg)
        else
            theme.bg;
        const fg = if (!selected) theme.text else if (st.ins_focus == .rack) theme.focus_fg else theme.chosen_fg;
        if (selected) c.putRepeat(1, y, LIST_W - 1, ' ', fg, bg);

        if (idx < it_ins) {
            const m = st.module.?;
            const blank = m.instruments[idx].isBlank();
            const nm = if (blank) EMPTY_ROW else m.instruments[idx].name;
            const tag = std.fmt.bufPrint(&buf, "I{X:0>2}", .{idx + 1}) catch "I??";
            c.putStr(1, y, tag, if (selected) fg else if (blank) theme.dots else theme.ins_col, bg);
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
        } else if (idx < it_ins + it_smp) {
            const m = st.module.?;
            const si = idx - it_ins;
            const blank = m.samples[si].isBlank();
            const nm = if (blank) EMPTY_ROW else m.samples[si].name;
            const tag = std.fmt.bufPrint(&buf, "P{X:0>2}", .{si + 1}) catch "P??";
            c.putStr(1, y, tag, if (selected) fg else if (blank) theme.dots else theme.vol_col, bg);
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
        } else if (idx < it_ins + it_smp + st.sid_pool.len) {
            const si = idx - it_ins - it_smp;
            const inst = &st.sid_pool[si];
            const tag = std.fmt.bufPrint(&buf, "S{X:0>2}", .{si + 1}) catch "S??";
            // past the export cap: the slot exists and plays, it just
            // cannot leave. Pink is the rack's "this one is different"
            // colour, and it names WHICH instruments are the problem —
            // a count alone would not.
            const blank = inst.isBlank();
            const tag_fg = if (selected) fg else if (si >= cap) theme.accent_pink else if (blank) theme.dots else theme.sid_hdr;
            c.putStr(1, y, tag, tag_fg, bg);
            const nm = if (blank) EMPTY_ROW else inst.nameTrim();
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
        } else if (idx >= st.secBase(.dusk) and st.secExists(.dusk)) {
            // XIV — THE DUSK BANK: the D## row's law one bank over (a
            // blank K## IS the default patch, AFTERGLOW, and it sounds).
            const ki = idx - st.secBase(.dusk);
            const patch: ?*const duskm.Patch = if (ki < st.dusk_bank.len)
                &st.dusk_bank[ki]
            else
                null;
            const blank = if (patch) |pp| pp.isBlank() else true;
            const tag = std.fmt.bufPrint(&buf, "K{X:0>2}", .{ki + 1}) catch "K??";
            c.putStr(1, y, tag, if (selected) fg else if (blank) theme.text_dim else theme.sid_hdr, bg);
            const nm = if (patch) |pp| pp.nameTrim() else "";
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
            if (patch) |pp| {
                if (pp.engine != duskm.ENGINE_DUSK_V1) {
                    const vt = std.fmt.bufPrint(&buf, "v{d}", .{pp.engine}) catch "v?";
                    c.putStr(LIST_W - 1 - vt.len, y, vt, theme.accent_pink, bg);
                }
            }
        } else if (idx >= st.secBase(.dust) and st.secExists(.dust)) {
            // XIII.b — THE DUST BANK. A blank D## IS the default patch
            // (the slot law), so an untouched row shows the default's own
            // name dim rather than "- empty -": every slot here MAKES A
            // SOUND, which is the saw-solo precedent one synth over.
            const di = idx - st.secBase(.dust);
            const patch: ?*const dustm.Patch = if (di < st.dust_bank.len)
                &st.dust_bank[di]
            else
                null;
            const blank = if (patch) |pp| pp.isBlank() else true;
            const tag = std.fmt.bufPrint(&buf, "D{X:0>2}", .{di + 1}) catch "D??";
            c.putStr(1, y, tag, if (selected) fg else if (blank) theme.text_dim else theme.sid_hdr, bg);
            const nm = if (patch) |pp| pp.nameTrim() else "";
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
            // XIII.f — a foreign engine byte wears its version on the
            // row (right edge, over the name's tail if it must); the
            // detail pane's banner explains it in words
            if (patch) |pp| {
                if (!dustm.enginePlays(pp.engine)) {
                    const vt = std.fmt.bufPrint(&buf, "v{d}", .{pp.engine}) catch "v?";
                    c.putStr(LIST_W - 1 - vt.len, y, vt, theme.accent_pink, bg);
                }
            }
        } else {
            // the SWM song's embedded instrument bank
            const wi = idx - it_ins - it_smp - st.sid_pool.len;
            const inst = &st.swm.?.instruments[wi];
            const blank = inst.isBlank();
            const tag = std.fmt.bufPrint(&buf, "W{X:0>2}", .{wi + 1}) catch "W??";
            c.putStr(1, y, tag, if (selected) fg else if (blank) theme.dots else theme.sid_hdr, bg);
            const nm = if (blank) EMPTY_ROW else inst.nameTrim();
            putListName(c, y, nm, if (selected) fg else if (blank) theme.text_dim else fg, bg);
        }
    }
    // the help window's scrollbar, on the rack too (m64) — it no-ops
    // while everything fits
    widgets.scrollbar(c, LIST_W - 1, LIST_TOP, vis, total - start, vis, st.ins_scroll);

    // the CONSTANT button row — the rack's virtual last slot (m64):
    // Down past the last entry lands here, LEFT/RIGHT pick one, ENTER
    // (or 'i': the piano only claims keys over a real instrument)
    // fires it. COPY/DELETE are NOT here: they belong to the instrument
    // under the cursor (walking down here could only ever copy the
    // LAST one — m64's catch), so they live on ^D and BKSP. LOAD and
    // SAVE left the row in the VIII refinements for the same reason,
    // one step further: they belong to the SLOT, and the detail pane is
    // where you are standing on one.
    //
    // A button at its RAIL is drawn dim — [EXPAND +20] on a section
    // already showing every slot it has, [SHRINK] on one already the
    // size of the song, [+I##] with no empty slot or no sample to seed
    // from. So the lit chips are the ones that would do something, and
    // a lit EXPAND is the only thing on this page that says "there are
    // more slots down there".
    const on_buttons = st.ins_sel >= total;
    var bbtns: [hud.State.MAX_RACK_BTNS]hud.State.RackBtn = undefined;
    var bchips: [hud.State.MAX_RACK_BTNS]screens.Chip = undefined;
    // the block wraps in GROUPS (the extent pair keeps its own row) and
    // sits on the separator, whatever height it came out at
    const lay = st.rackBtnLayout(LIST_W - 1, &bchips);
    const btop = h - hud.FOOT_ROWS - lay.rows;
    for (st.rackButtons(&bbtns), 0..) |b, bi| {
        const armed = on_buttons and st.rack_btn == bi;
        const live = st.rackBtnLive(b);
        const fg = if (armed)
            theme.focus_fg
        else if (live) theme.text_bright else theme.text_dim;
        const bg = if (armed) theme.focus_bg else theme.button_bg;
        const lbl = b.label();
        const bx = 1 + lay.chips[bi].x;
        const by = btop + lay.chips[bi].row;
        c.put(bx, by, '[', bg, bg); // the chip's own ground: widgets.button
        c.putStr(bx + 1, by, lbl, fg, bg);
        c.put(bx + 1 + lbl.len, by, ']', bg, bg);
    }

    // vertical separator
    var y: usize = DETAIL_TOP;
    while (y < h - hud.FOOT_ROWS) : (y += 1) c.put(LIST_W + 1, y, '│', theme.sep, theme.bg);

    // ---- right pane: detail ------------------------------------------
    //
    // XVIII.h — THE PANE SCROLLS (m64: *"when the cursor would go out
    // of screen ... that should just scroll the whole content"*). The
    // face is handed a view that is `det_scroll` rows TALLER than the
    // room it has and lands that much higher, so a card too long for
    // the window walks up under the cursor instead of being cut off at
    // the band. `followDetailScroll` decided the number before this
    // draw, by watching a measuring one.
    {
        var view = c.viewScroll(st.det_scroll, DETAIL_TOP, DETAIL_TAIL);
        drawDetail(&view, st);
    }
    // ... and it says so, with the rack's own scrollbar (m64's ask):
    // one column in from the page's right edge, over the band the body
    // occupies. It no-ops while everything fits.
    widgets.scrollbar(
        c,
        w -| 1,
        DETAIL_TOP,
        detailRows(h),
        (st.det_reach + 1) -| DETAIL_TOP,
        detailRows(h),
        st.det_scroll,
    );

    // ---- footer ------------------------------------------------------
    c.fillRow(h - 1, theme.text, theme.header_bg);
    var obuf: [112]u8 = undefined;
    // the editor's keys change with the pane the cursor is in, so the
    // footer says what THIS field does, not what the screen can do
    // (these stay inside 80 columns beside the [test oct N] chip — the
    // help popup carries the rest)
    const foot = if (st.ins_focus == .editor and st.dustSelIdx() != null)
        (if (st.dust_ed.zone == .strip)
            "LEFT/RIGHT turn the tab  DOWN edits  ESC back"
        else if (st.dust_ed.zone == .syn)
            "SHIFT+LEFT/RIGHT pick the slot  DOWN edits  ESC back"
        else if (st.dust_ed.face == .tables)
            // 'f' is a hex DIGIT on a step cell (s96), so follow is a
            // header-cell key — the footer used to promise it everywhere
            "arrows  SH+arrows nudge  ENTER +step  BKSP -step  header: f follow"
        else
            "arrows move  digits type  SH+arrows nudge  SPACE jam  ESC back")
    else if (st.ins_focus == .editor and st.duskSelIdx() != null)
        (if (st.dusk_ed.zone == .strip)
            "LEFT/RIGHT turn the tab  DOWN edits  ESC back"
        else if (st.dusk_ed.zone == .syn)
            "SHIFT+LEFT/RIGHT pick the slot  DOWN edits  ESC back"
        else
            "arrows move  digits type  SH+arrows nudge  SPACE jam  ESC back")
    else if (st.ins_focus == .editor and st.smpSel() != null)
        (if (smpedit.slotOf(st.smp_ed.cur.idx).kind == .frames)
            "arrows move  digits type  z zero-cross  SPACE jam  ESC back"
        else
            "arrows move  digits type  ENTER switch  SPACE jam  ESC back")
    else if (st.ins_focus == .editor and st.itiSel() != null)
        (if (st.iti_ed.on_strip)
            "LEFT/RIGHT turn the page  DOWN edits  ESC back"
        else if (st.iti_ed.sub == .map)
            "arrows  digits sample  SH+arrows transpose  a spread  ESC back"
        else if (st.iti_ed.sub.kind() != null)
            "arrows  digits type  SH+arrows drag  ENTER +node  BKSP -node"
        else
            "arrows move  digits type  ENTER switch  SPACE jam  ESC back")
    else if (st.ins_focus == .editor)
        (if (st.swi_ed.cur.pane == .header)
            "arrows move  hex types  ENTER toggle  SPACE jam  ESC back"
        else
            "arrows  hex types  ENTER picks  INS +row  BKSP -row  g gate-off  SPACE jam")
    else
        std.fmt.bufPrint(
            &obuf,
            "TAB/F4 next list  UP/DN select  RIGHT edit  SPACE jam: Z..M Q2W3.. (oct {d})  [ ] octave",
            .{st.jam_octave},
        ) catch "";
    // THE FOOTER'S SPACE PROMISE FOLLOWS THE FIELD (s124): on a text
    // field (a NAME, a macro label) SPACE types — the text exception —
    // so the footer must not promise the jam there. Computed from `st`
    // alone, the banks being mirrored into it, so the dump twin and the
    // live road draw one line.
    const on_text = st.ins_focus == .editor and st.text_edit and
        (if (st.dustSelIdx()) |di|
            (di < st.dust_bank.len and dustedit.onTextField(&st.dust_ed, &st.dust_bank[di]))
        else if (st.duskSelIdx()) |ki|
            (ki < st.dusk_bank.len and duskedit.onTextField(&st.dusk_ed, &st.dusk_bank[ki]))
        else if (st.smpSel() != null)
            smpedit.onTextField(&st.smp_ed)
        else if (st.itiSel() != null)
            insedit.onTextField(&st.iti_ed)
        else
            swiedit.onTextField(&st.swi_ed));
    const foot_line: []const u8 = if (on_text)
        "type the name  BKSP deletes  ENTER keeps it  ESC takes it back"
    else
        foot;
    c.putStr(1, h - 1, foot_line, theme.text, theme.header_bg);
    var tbuf: [24]u8 = undefined;
    const on_it_entry = st.ins_sel < st.sidBase() and st.module != null;
    const tag: []const u8 = if (st.ins_focus == .editor)
        std.fmt.bufPrint(&tbuf, "[jam oct {d}]", .{st.jam_octave}) catch "[jam oct]"
    else if (st.dustSelIdx() != null)
        // XIII.b: a D## row is PLAYABLE — the piano sounds it on the
        // selected slot, so the tag must not read as the button row's
        // "keys fall through" (which is what `>= insCount()` used to
        // mean, before a section lived above that number)
        (if (st.rig.dustCount() > 0) "[jam: DUST]" else "[no DUST armed]")
    else if (st.duskSelIdx() != null)
        (if (st.rig.duskCount() > 0) "[jam: DUSK]" else "[no DUSK armed]")
    else if (st.ins_sel >= st.insCount())
        "[load]" // the button slot: keys fall through to the keymap
    else if (on_it_entry)
        "[jam: PCM]"
    else if (st.jam_ready)
        std.fmt.bufPrint(&tbuf, "[jam: SID {s}]", .{st.sid_model_name}) catch "[jam]"
    else
        "[no SID engine]";
    var tw = hud.drawTimeChip(c, st);
    // THE MODE IS NEVER A GUESS (s62; s102): the same pink JAM flag
    // the pattern footer wears — the only inverted thing on the bar —
    // slides in left of the clock while the piano owns the keys.
    if (!st.edit_mode and c.w > tw + 7) {
        c.putStr(c.w -| 1 -| tw -| 5, h - 1, " JAM ", theme.bg, theme.accent_pink);
        tw += 6;
    }
    // s62's rule, which this footer was left out of: a right-aligned tag
    // guarded only by "does it fit on the row" MEETS the hint on its
    // left — at 80 columns the jam chip was printing over the tail of
    // this line. `drawFooterTag` drops it instead of overlapping.
    _ = hud.drawFooterTag(c, tag, 1 + foot.len, tw);
}

// ------------------------------------------------- THE DETAIL PANE
//
// One dispatch: which editor the right-hand pane holds is decided by
// WHAT THE RACK NAMES and never by a mode (the s42 one-list rule). It
// is its own function since XVIII.h, because the pane is drawn TWICE a
// frame — once into a measuring canvas that reads the cursor's row and
// how far the content reaches, then once for real into the scrolled
// window that answer picked.
fn drawDetail(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const sec = st.rackSec();
    const total = st.rackEnd();
    const it_ins = st.itInsCount();
    const it_smp = st.itSmpCount();
    const chips = @max(st.rig.activeCount(), 1);
    const cap = swexport.instCap(chips);
    const pool_used = st.poolUsed();
    const over = pool_used > cap;
    if (st.ins_sel >= total) {
        const lead = if (total == 0) "this list is empty" else "buttons for the whole list";
        c.putStr(DETAIL_X, 4, lead, theme.text_dim, theme.bg);
        // THE FILE MODE writes the IMPORT line (s41/s42): each mode
        // names what the source can BE, because the kind a file carries
        // is the thing that decides where its parts land (V.3).
        switch (st.fileMode()) {
            .swm => c.putStr(DETAIL_X, 6, "IMPORT  an instrument out of another .swm/.sws/.swt/.swq", theme.text, theme.bg),
            // [CO] and [DUET] have BOTH homes, so both source kinds land
            // here — the whole of V.3's "the source file picks the kind",
            // said on the card that offers the button
            .co => c.putStr(DETAIL_X, 6, "IMPORT  a SID instrument (.swm) or a sample (.it)", theme.text, theme.bg),
            // ... and a [DUET] with a synth slot armed has a third home
            // (s107): the D##/K## banks of any project ever saved. The
            // line names it only when it is TRUE — with nothing armed
            // the dialog does not list a .zon either
            .zon => c.putStr(DETAIL_X, 6, if (st.synthArms().any())
                "IMPORT  a SID instrument (.swm), a sample (.it) or a patch (.zon)"
            else
                "IMPORT  a SID instrument (.swm) or a sample (.it)", theme.text, theme.bg),
            // V.3 gave [IT] its first IMPORT: samples travel where SID
            // instruments cannot
            .it => c.putStr(DETAIL_X, 6, "IMPORT  a sample out of another .it song", theme.text, theme.bg),
        }
        // m64, s181: a SID instrument keeps its number (`insimport.slotFor`)
        c.putStr(DETAIL_X, 7, switch (st.fileMode()) {
            .swm => "        -> its own number if that slot is free, else the next free one",
            .co, .zon => "        -> the next free slot; a SID instrument keeps its number if it is free",
            .it => "        -> the next free slot, always",
        }, theme.text_dim, theme.bg);
        // +I## says which of its two rails is holding it, since a dim
        // chip with no sentence beside it reads as a broken key
        if (st.module) |m| {
            if (!m.flags.instruments)
                c.putStr(DETAIL_X, 8, "+I##  needs INSTRUMENT mode - the PROJECT page's SOUNDS switch turns it on", theme.text_dim, theme.bg)
            else if (m.firstBlankInstrument() == null)
                c.putStr(DETAIL_X, 8, "+I##  every I## slot holds an instrument - BKSP clears one", theme.text_dim, theme.bg)
            else if (st.pcmSlotCount() == 0)
                c.putStr(DETAIL_X, 8, "+I##  no samples yet - an instrument maps them, so load one first", theme.text_dim, theme.bg)
            else
                c.putStr(DETAIL_X, 8, "+I##  a new IT instrument in the first empty slot: pick the sample", theme.text, theme.bg);
        }
        // the extent pair, with THIS section's numbers in it
        var eb: [96]u8 = undefined;
        const ext_line = std.fmt.bufPrint(&eb, "EXPAND +{X:0>2} / SHRINK   show more of the {X:0>2} {s} slots, or just the {X:0>2} in use", .{
            hud.RACK_EXTENT_STEP, st.secSlots(sec), hud.secTag(sec), st.secUsed(sec),
        }) catch "";
        c.putStr(DETAIL_X, 10, ext_line, theme.text, theme.bg);
        c.putStr(DETAIL_X, 11, "LEFT/RIGHT pick, ENTER fires", theme.text_dim, theme.bg);
        // where the verbs that are NOT here went (VIII.3b): onto the
        // slot, which is the only place they are unambiguous
        if (sec == .dust or sec == .dusk) {
            // a patch slot is never EMPTY, so its CLEAR is "back to the
            // default patch" (s123 gave the lists both verbs)
            c.putStr(DETAIL_X, 12, "(a D##/K## is shaped on its faces - walk RIGHT into one;", theme.text_dim, theme.bg);
            c.putStr(DETAIL_X, 13, " ^D duplicates it to a free slot, BKSP puts the default patch back;", theme.text_dim, theme.bg);
            c.putStr(DETAIL_X, 14, " ALT+C copies it, ALT+P pastes over it - in this song or another)", theme.text_dim, theme.bg);
        } else {
            c.putStr(DETAIL_X, 12, "(CLEAR, LOAD and SAVE live INSIDE a slot - walk RIGHT into one;", theme.text_dim, theme.bg);
            c.putStr(DETAIL_X, 13, " ^D duplicates and BKSP clears the slot the cursor is ON;", theme.text_dim, theme.bg);
            c.putStr(DETAIL_X, 14, " ALT+C copies it, ALT+P pastes over it - in this song or another)", theme.text_dim, theme.bg);
        }
        // the ceiling, on the card you are standing on when you add
        // one (HISTORY s20 — it used to bite only at export): the
        // BANK's when an SWM is present, the export pool's in the
        // duet, and — since V.3 gave [IT] an add road — IT's own 99
        // there, which is a REFUSAL and not a warning
        var cb: [96]u8 = undefined;
        switch (st.fileMode()) {
            .swm, .co => {
                const wchips = st.swm.?.chips();
                const wcap = st.swm.?.instruments.len; // the bank IS the cap now
                const wn = st.swm.?.instrumentCount();
                const full = st.swm.?.firstBlankInstrument() == null;
                const bank_line = std.fmt.bufPrint(&cb, "bank {d} of {d} (a {d}SID SID-Wizard's instrument memory){s}", .{
                    wn, wcap, wchips, @as([]const u8, if (full) " - FULL" else ""),
                }) catch "";
                c.putStr(DETAIL_X, 15, bank_line, if (full) theme.accent_pink else theme.text_dim, theme.bg);
            },
            .zon => {
                const cap_line = if (over)
                    std.fmt.bufPrint(&cb, "SID pool {d} of {d}: a {d}SID SID-Wizard selects {d} - EXPORT WILL REFUSE", .{
                        pool_used, cap, chips, cap,
                    }) catch ""
                else
                    std.fmt.bufPrint(&cb, "SID pool {d} of {d} ({d} chip{s}; a second chip costs seven slots)", .{
                        pool_used, cap, chips, if (chips == 1) "" else "s",
                    }) catch "";
                c.putStr(DETAIL_X, 15, cap_line, if (over) theme.accent_pink else theme.text_dim, theme.bg);
            },
            .it => {
                // THE `.len` TRIAGE, sixth instance (VIII.6 found the
                // fifth): this line has said "samples 255 of 99" since
                // VIII.3 gave the table its whole address space, because
                // `itSmpCount` is the SPACE and the sentence wanted the
                // CONTENT. Both numbers are here now, and the ceiling it
                // names is the one the law actually enforces — the slot
                // count — not s46's 99.
                const im = st.module.?;
                const used = im.sampleCount();
                const full = im.firstBlankSample() == null;
                const smp_line = std.fmt.bufPrint(&cb, "samples {d} of {d} slots{s}", .{
                    used, it_smp, @as([]const u8, if (full) " - FULL" else ""),
                }) catch "";
                c.putStr(DETAIL_X, 15, smp_line, if (full) theme.accent_pink else theme.text_dim, theme.bg);
            },
        }
    } else if (st.ins_sel < it_ins) {
        drawItDetail(c, st, st.ins_sel);
    } else if (st.ins_sel < it_ins + it_smp) {
        drawSmpDetail(c, st, st.ins_sel - it_ins);
    } else if (st.dustSelIdx()) |di| {
        drawDustDetail(c, st, di, w);
    } else if (st.duskSelIdx()) |ki| {
        drawDuskDetail(c, st, ki, w);
    } else if (st.ins_sel < it_ins + it_smp + st.sid_pool.len) {
        const si = st.ins_sel - it_ins - it_smp;
        const src = if (si < st.sid_files.len) st.sid_files[si] else "";
        drawSwiDetail(c, st, &st.sid_pool[si], src, w);
    } else {
        const wi = st.ins_sel - it_ins - it_smp - st.sid_pool.len;
        const src = if (st.swm_path) |p| std.fs.path.basename(p) else "(swm)";
        drawSwiDetail(c, st, &st.swm.?.instruments[wi], src, w);
    }
}

// ------------------------------------------------------------- IT detail
//
// THE I## EDITOR (I.2b). The card became five SUB-PAGES behind a
// selector strip that is a STOP on the same cursor (the subtune-picker
// precedent): GENERAL and MAP edit through insedit's reducer, the
// three envelope pages are read-only cards until I.2c lands the node
// editor. Same focus model as the other two editors in this pane, same
// pink field cursor, same self-explaining hint line — which on this
// page is where IT's instrument semantics get TAUGHT.

/// First content row of a sub-page. The strip is the pane's TOP line
/// (m64: the cursor's top stop should also SIT on top) and the name
/// rides the row below it, where DOWN from the strip lands.
pub const STRIP_Y: usize = DETAIL_TOP;
const ITI_TOP: usize = 5;

/// Map rows that fit: down to the air above the hint line.
pub fn itiMapRowsVisible(h: usize) usize {
    return if (h > ITI_TOP + 3) h - ITI_TOP - 3 else 1;
}

fn drawItDetail(c: *TextCanvas, st: *const hud.State, idx: usize) void {
    var buf: [128]u8 = undefined;
    const m = st.module.?;
    const inst = &m.instruments[idx];
    const x = DETAIL_X;
    const w = c.w;
    const focused = st.ins_focus == .editor;

    // ---- the sub-page strip, on top ----------------------------------
    drawItStrip(c, st, inst);

    // ---- the name row below it: the name IS a field ------------------
    // ... and it says so since s108 (m64: *"the pink name field: we
    // should give it the label NAME"*) — every other value on every
    // pane wears its label, and the one field you type prose into was
    // the one you had to recognise by its colour.
    c.putStr(x, 3, "NAME", theme.text_dim, theme.bg);
    ifield(c, st, .name, inst, &buf);
    // in sample mode the tag says PARKED: the editor still edits and
    // the writer still saves, but no pattern reaches an I## until the
    // cockpit's SOUNDS switch says INSTRUMENTS (I.2d)
    if (m.flags.instruments)
        c.putStr(x + ITI_KIND_DX, 3, "IMPULSE INSTRUMENT", theme.text_dim, theme.bg)
    else
        c.putStr(x + ITI_KIND_DX, 3, "PARKED (sample mode)", theme.pink_dim, theme.bg);
    drawSlotSource(c, 3, slotSrcX(
        &screens.SLOT_BTNS_PLAIN,
        ITI_BTN_DX,
        w,
        srcTail(inst.filename, st.dirty),
    ), inst.filename, st.dirty);

    switch (st.iti_ed.sub) {
        .general => drawItGeneral(c, st, inst, &buf),
        .map => drawItMap(c, st, inst, &buf),
        .vol, .pan, .pitch => drawItEnvEditor(c, st, inst, st.iti_ed.sub, &buf),
    }

    // ---- what the field under the cursor DOES ------------------------
    c.endContent(); // XVIII.h: the hint is furniture, not the pane's floor
    if (focused) {
        var hint: [200]u8 = undefined;
        const text = insedit.describe(inst, &st.iti_ed, &hint);
        c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        const room = w -| (x + 2);
        c.putStr(x + 2, c.h - 2, text[0..@min(text.len, room)], theme.text, theme.bg);
    } else {
        const tx = drawRackVerbs(c, x, c.h - 2, false);
        c.putStr(tx, c.h - 2, "jam: piano rows", theme.text_dim, theme.bg);
        c.putStr(tx + 17, c.h - 2, "SH+SPACE all off", theme.text_dim, theme.bg);
    }
}

/// THE RACK'S VERBS — the footer every detail pane draws while the LIST
/// holds the cursor: what the keys do to the slot it is on. One helper,
/// so the five lists cannot drift apart. XXXII put the clipboard's pair
/// here (m64's spec: the footer names ALT+C / ALT+P) and ^D became
/// "duplicates" beside it — two keys that both said "copies" would read
/// as one. Returns the column the pane's own dim tail starts at.
///
/// On a row too narrow for all of it (80 columns), "RIGHT edits" goes
/// first: stepping into the pane you are looking at is the one move the
/// screen already says, and the four verbs on the SLOT are not.
fn drawRackVerbs(c: *TextCanvas, x: usize, y: usize, bksp: bool) usize {
    const all = [_][]const u8{ "RIGHT edits", "ALT+C copy", "ALT+P paste", "^D duplicates", "BKSP clears" };
    const verbs = if (bksp) all[0..] else all[0..4];
    var need: usize = 0;
    for (verbs) |v| need += v.len + 2;
    const skip: usize = if (x + need - 2 > c.w) 1 else 0;
    var col = x;
    for (verbs[skip..]) |v| {
        c.putStr(col, y, v, theme.text, theme.bg);
        col += v.len + 2;
    }
    return col;
}

/// The strip: GENERAL · MAP · VOL · PAN · PITCH. The active page reads
/// pink; the cursor standing ON the strip wears the block; an envelope
/// page whose envelope is OFF recedes (the glance: which of the three
/// this instrument actually uses).
fn drawItStrip(c: *TextCanvas, st: *const hud.State, inst: *const itf.Instrument) void {
    const ed = &st.iti_ed;
    const focused = st.ins_focus == .editor;
    var x = DETAIL_X;
    inline for (comptime std.enums.values(insedit.SubPage), 0..) |sub, i| {
        const lbl = sub.label();
        const active = sub == ed.sub;
        const on_cursor = focused and ed.on_strip and active;
        const carries: bool = switch (sub) {
            .vol => inst.vol_env.on,
            .pan => inst.pan_env.on,
            .pitch => inst.pitch_env.on,
            else => true,
        };
        const fg = if (on_cursor) theme.bg else if (active) theme.accent_pink else if (carries) theme.text else theme.text_dim;
        const bg = if (on_cursor) theme.focus_bg else theme.bg;
        c.putStr(x, STRIP_Y, lbl, fg, bg);
        x += lbl.len;
        if (i + 1 < insedit.N_SUBPAGES) {
            c.put(x + 1, STRIP_Y, 0x00B7, theme.sep, theme.bg); // ·
            x += 3;
        }
    }
}

// ------------------------------------------------- THE SLOT'S BUTTONS
//
// VIII.3b, m64's ask: *"the user chooses a sample by number and THERE
// can do: CLEAR, LOAD SAMPLE, SAVE."* The block rides the detail pane's
// TITLE ROW beside s39's `[SAVE]` when the width affords it, and drops
// to its own row at the pane's left margin when it does not — m64's own
// call: one row normally, wrapping at the 80-column floor rather than
// eating the pane's prose. All three detail panes share the geometry,
// so a button is in the same place whatever kind of slot you stand on.

/// Where the block sits and how wide each button is, in SCREEN terms
/// (x relative to `DETAIL_X`). One row beside the pane's own title text
/// when the width affords it, else one row of its own at the pane's
/// left margin — m64's call, and the reason each pane names BOTH rows:
/// the panes' grids are not the same shape, so the free row under the
/// title is at a different y in each of the three.
const BtnRect = struct { dx: usize, y: usize, w: usize };

/// s108 — DO THE BUTTONS KEEP THE TITLE ROW? `tail` is what the row's
/// RIGHT EDGE has asked for (the source name, `srcTail`), and the
/// buttons yield to it: they have a free row of their own to drop to,
/// the name has nowhere else to go. m64's own call, from the screenshot
/// where the two collided — the name was drawn first and the buttons
/// painted straight over it (`[SAVE]A[EDIT]for Me, a Toot to You.wav`).
fn slotBtnsFit(btns: []const screens.SlotBtn, anchor: usize, w: usize, tail: usize) bool {
    return anchor + screens.slotBtnWidth(btns) + tail <= w -| DETAIL_X;
}

fn slotBtnRect(
    btns: []const screens.SlotBtn,
    i: usize,
    anchor: usize, // dx past the title's own text
    title_y: usize,
    wrap_y: usize, // the free row below it
    w: usize,
    tail: usize, // what the source name wants on the same row
) BtnRect {
    const fits = slotBtnsFit(btns, anchor, w, tail);
    var dx: usize = if (fits) anchor else 0;
    for (btns[0..@min(i, btns.len)]) |b| dx += b.width();
    return .{
        .dx = dx,
        .y = if (fits) title_y else wrap_y,
        .w = btns[@min(i, btns.len - 1)].label().len + 2,
    };
}

/// How many columns the SOURCE NAME asks of the title row: itself, the
/// dirty star's column in front of it, one column of air off whatever
/// sits to its left, and the page's own right margin (which every row
/// keeps). Those three spare columns are what make the promise exact —
/// a row the buttons KEEP is a row the name is drawn WHOLE on, never a
/// name one letter short of fitting and ellipsized anyway. THE STAR'S
/// COLUMN IS KEPT WHETHER OR NOT IT IS LIT: it appears the moment you
/// type, and a row that reflowed under your hands as it lit would be a
/// worse bargain than the column it saves. Zero when the slot came from
/// nowhere: a pane with no file to name pushes no button anywhere.
fn srcTail(src: []const u8, _: bool) usize {
    if (src.len == 0) return 0;
    return src.len + 3;
}

/// The first column the source name may use: past the buttons when they
/// kept the title row, or where they would have started when they gave
/// it up. One arithmetic for both, so the two can never disagree again.
fn slotSrcX(btns: []const screens.SlotBtn, anchor: usize, w: usize, tail: usize) usize {
    return DETAIL_X + anchor +
        if (slotBtnsFit(btns, anchor, w, tail)) screens.slotBtnWidth(btns) else 0;
}

/// THE SOURCE NAME on a detail pane's title row — the file this slot
/// came from, right-aligned at the page's edge, dim, with the session's
/// dirty star in front of it. It takes the room `left` leaves and
/// ELLIPSIZES into it: a long name on a narrow window reads
/// `A Blow for Me, a…` rather than overwriting the row, and a name that
/// cannot show four letters is not drawn at all (a stub of a filename
/// teaches nothing, and the LOAD dialog names the file in full).
fn drawSlotSource(c: *TextCanvas, y: usize, left: usize, src: []const u8, dirty: bool) void {
    if (src.len == 0) return;
    const right = c.w -| 1; // one past the last column the name may use
    const star: usize = 1; // the mark's column, kept lit or not
    // one column of air off whatever is to the left — the same column
    // `srcTail` reserved, so the fit test and the drawing agree
    const avail = (right -| left) -| 1;
    if (avail < star + 4) return;
    var n = @min(src.len, avail - star);
    const cut = n < src.len;
    if (cut) {
        n -= 1; // ... the ellipsis takes the last column
        while (n > 0 and src[n] & 0xC0 == 0x80) n -= 1; // never mid-codepoint
    }
    const x = right - (star + n + @intFromBool(cut));
    if (dirty) c.put(x, y, '*', theme.accent_pink, theme.bg);
    c.putStr(x + star, y, src[0..n], theme.text_dim, theme.bg);
    if (cut) c.put(x + star + n, y, 0x2026, theme.text_dim, theme.bg); // …
}

/// Which button in the pane's list a field is (null = not one).
fn btnIdx(fields: anytype, f: anytype) ?usize {
    for (fields, 0..) |x, i| {
        if (x == f) return i;
    }
    return null;
}

/// `[LABEL]` in its rect, pink block when the cursor stands on it —
/// the same cursor every other field in the pane wears. A TOGGLE says
/// its state in the colour too (XVIII.h's [OSC]): hot while the thing
/// it shows is on screen, so the row reads back without being stood on.
fn drawSlotBtn(c: *TextCanvas, r: BtnRect, b: screens.SlotBtn, active: bool, lit: bool) void {
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "[{s}]", .{b.label()}) catch b.label();
    const fg = if (active) theme.focus_fg else if (lit) theme.accent_hot else theme.text_bright;
    const bg = if (active) theme.focus_bg else theme.button_bg;
    const x = DETAIL_X + r.dx;
    c.putRepeat(x, r.y, r.w, ' ', fg, bg);
    widgets.chip(c, x, r.y, text[0..@min(text.len, r.w)], fg, bg);
}

// ------------------------------------------------ XXXI THE BOTTOM ROW
//
// m64's ruling 7: every instrument type's FIRST SCREEN gets a button
// row BELOW ITS CONTENTS for the rarer verbs — [SHEET] first, the rest
// join it as they come (`screens.RARE_BTNS`). It is CONTENT, drawn
// before `c.endContent()`, so the pane scroll reaches it on a short
// window like any other row (GOTCHAS: the furniture order); one blank
// line stands between it and the face above. Where the face fills the
// pane to its foot (the P## card, the S## tables) that is the pane's
// last content row; where it ends early (I## GENERAL, D## and K##
// VOICE) the row follows the face down.

/// The row at `y`, at the pane's left margin, in the title row's chip
/// look; `at` = the button the cursor stands on (null = none).
fn drawRareRow(c: *TextCanvas, y: usize, at: ?usize) void {
    var dx: usize = 0;
    for (screens.RARE_BTNS, 0..) |b, i| {
        drawSlotBtn(c, .{ .dx = dx, .y = y, .w = b.label().len + 2 }, b, at == i, false);
        dx += b.width();
    }
}

// ---- GENERAL: the parameter grid -----------------------------------

/// Where a GENERAL field draws (insedit rows 1..5 land at ITI_TOP..).
/// THE COLUMN GRID (s40): two label columns (0 and 22), two value
/// columns (11 and 34) — every row lands its first value on the same
/// anchor, which is the whole difference between a card and a scatter.
/// THE TITLE ROW'S OWN COLUMNS (s108). The NAME label opens the row, so
/// the field and everything past it sit `LABEL_DX` over — one constant
/// per landmark, because the buttons, the kind tag and the source name
/// all have to move together or they land on each other.
const LABEL_DX: usize = 6; // "NAME" + two columns of air
const ITI_KIND_DX: usize = LABEL_DX + 27;
const ITI_BTN_DX: usize = ITI_KIND_DX + 20; // past "PARKED (sample mode)"

fn itiRectOf(f: insedit.Field) Rect {
    return switch (f) {
        .name => .{ .dx = LABEL_DX, .row = 0, .w = 25 },
        .b_clear, .b_clear_notes, .b_osc => .{ .dx = 0, .row = 0, .w = 0 }, // drawn by drawSlotBtn
        .b_sheet => .{ .dx = 0, .row = 0, .w = 0 }, // drawn by drawRareRow

        .nna => .{ .dx = 11, .row = 1, .w = 8 },
        .dct => .{ .dx = 34, .row = 1, .w = 5 },
        .dca => .{ .dx = 42, .row = 1, .w = 8 },

        .fadeout => .{ .dx = 11, .row = 2, .w = 4 },
        .global_vol => .{ .dx = 34, .row = 2, .w = 3 },

        .dfp_on => .{ .dx = 11, .row = 3, .w = 2 },
        .dfp => .{ .dx = 14, .row = 3, .w = 2 },
        .rand_vol => .{ .dx = 34, .row = 3, .w = 3 },
        .rand_pan => .{ .dx = 42, .row = 3, .w = 2 },

        .pps => .{ .dx = 11, .row = 4, .w = 3 },
        .ppc => .{ .dx = 34, .row = 4, .w = 3 },

        .ifc_on => .{ .dx = 11, .row = 5, .w = 2 },
        .ifc => .{ .dx = 14, .row = 5, .w = 3 },
        .ifr_on => .{ .dx = 34, .row = 5, .w = 2 },
        .ifr => .{ .dx = 37, .row = 5, .w = 3 },
    };
}

fn itiRowY(row: usize) usize {
    return if (row == 0) STRIP_Y + 1 else ITI_TOP + row - 1; // the name, under the strip
}

fn drawItGeneral(c: *TextCanvas, st: *const hud.State, inst: *const itf.Instrument, buf: []u8) void {
    const x = DETAIL_X;
    c.putStr(x, itiRowY(1), "NNA", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, itiRowY(1), "DUP", theme.chan_hdr, theme.bg);
    // the check's catch runs the action: DUP  NOTE > FADE reads as the
    // sentence it is ("the same note again > fade the old voice")
    c.put(x + 40, itiRowY(1), '>', theme.text_dim, theme.bg);
    c.putStr(x, itiRowY(2), "FADEOUT", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, itiRowY(2), "INS-VOL", theme.chan_hdr, theme.bg);
    c.putStr(x, itiRowY(3), "PAN", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, itiRowY(3), "RANDOM", theme.chan_hdr, theme.bg);
    c.putStr(x + 30, itiRowY(3), "vol", theme.text_dim, theme.bg);
    c.putStr(x + 38, itiRowY(3), "pan", theme.text_dim, theme.bg);
    c.putStr(x, itiRowY(4), "P-PAN", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, itiRowY(4), "CENTRE", theme.chan_hdr, theme.bg);
    c.putStr(x, itiRowY(5), "CUTOFF", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, itiRowY(5), "RESONANCE", theme.chan_hdr, theme.bg);
    inline for (comptime std.enums.values(insedit.Field)) |f| {
        if (f != .name and btnIdx(insedit.RARE_BTN_FIELDS[0..], f) == null) ifield(c, st, f, inst, buf);
    }

    // the divider the sample pane wears: the fields above, the
    // envelope glance below
    c.putRepeat(x, ITI_TOP + 5, c.w -| x -| 1, 0x2500, theme.section_rule, theme.bg); // ─

    // the three envelopes, at a glance (their pages sit on the strip)
    var b2: [96]u8 = undefined;
    drawEnvLine(c, x, ITI_TOP + 6, &b2, "VOL-ENV", &inst.vol_env, false);
    drawEnvLine(c, x, ITI_TOP + 7, &b2, "PAN-ENV", &inst.pan_env, true);
    drawEnvLine(c, x, ITI_TOP + 8, &b2, "PITCH-ENV", &inst.pitch_env, true);
    // XXXI THE BOTTOM ROW, one blank line under the envelope glance
    drawRareRow(c, ITI_TOP + 10, if (st.ins_focus == .editor and !st.iti_ed.on_strip)
        btnIdx(insedit.RARE_BTN_FIELDS[0..], insedit.slotOf(st.iti_ed.cur.idx).f)
    else
        null);
    if (st.ins_focus != .editor)
        c.putStr(x, ITI_TOP + 12, "(piano rows jam this instrument on background voices)", theme.text_dim, theme.bg);
}

/// One GENERAL field: value in its rect, pink block when focused (the
/// pattern editor's cursor, everywhere it goes).
fn ifield(
    c: *TextCanvas,
    st: *const hud.State,
    f: insedit.Field,
    inst: *const itf.Instrument,
    buf: []u8,
) void {
    // THE SLOT'S BUTTONS ride their own geometry (the title row when
    // it fits, its own row below when it does not) — the pane's grid
    // has no y for that, so they draw before the rect table is asked
    if (btnIdx(insedit.SLOT_BTN_FIELDS[0..], f)) |bi| {
        const BTNS: []const screens.SlotBtn = &screens.SLOT_BTNS_PLAIN;
        // past "PARKED (sample mode)", the longer of the two kind tags;
        // the free row is 4
        return drawSlotBtn(c, slotBtnRect(BTNS, bi, ITI_BTN_DX, 3, 4, c.w, srcTail(
            inst.filename,
            st.dirty,
        )), BTNS[bi], st.ins_focus == .editor and
            !st.iti_ed.on_strip and st.iti_ed.sub == .general and
            insedit.slotOf(st.iti_ed.cur.idx).f == f, f == .b_osc and st.osc_open);
    }
    const r = itiRectOf(f);
    const x = DETAIL_X + r.dx;
    const y = itiRowY(r.row);
    const v = insedit.value(inst, f);
    var nb: [3]u8 = undefined;
    const text: []const u8 = switch (f) {
        .name => inst.name,
        .b_clear, .b_clear_notes => "",
        .nna => switch (v) {
            0 => "CUT",
            1 => "CONTINUE",
            2 => "NOTE-OFF",
            else => "FADE",
        },
        .dct => switch (v) {
            0 => "OFF",
            1 => "NOTE",
            2 => "SMP",
            else => "INSTR",
        },
        .dca => switch (v) {
            0 => "CUT",
            1 => "NOTE-OFF",
            else => "FADE",
        },
        .dfp_on, .ifc_on, .ifr_on => if (v == 1) "ON" else "--",
        .ppc => itf.noteText(@intCast(v + 1), &nb),
        else => std.fmt.bufPrint(buf, "{d}", .{v}) catch "?",
    };
    const active = st.ins_focus == .editor and st.iti_ed.sub == .general and
        !st.iti_ed.on_strip and insedit.slotOf(st.iti_ed.cur.idx).f == f;
    if (active and insedit.entryEmpty(&st.iti_ed)) {
        c.putRepeat(x, y, r.w, ' ', theme.bg, theme.accent_pink);
        return;
    }
    const fg = if (active) theme.bg else ifieldColor(f, v, inst);
    const bg = if (active) theme.focus_bg else theme.bg;
    const n = @min(text.len, r.w);
    c.putRepeat(x, y, r.w, ' ', fg, bg);
    const left = switch (f) {
        .name, .nna, .dct, .dca, .dfp_on, .ifc_on, .ifr_on, .ppc => true,
        else => false,
    };
    c.putStr(if (left) x else x + r.w - n, y, text[0..n], fg, bg);
    if (active and f == .name and st.text_edit)
        widgets.valueChip(c, x, y, r.w, text[0..@min(n, st.iti_ed.name_len)], true, true);
}

/// A value that is DOING something reads bright; one that is only
/// stored recedes — a pan whose switch is off, a random depth of
/// zero. (The filter pair PLAYS since I.3d — armed reads bright and
/// means it.)
fn ifieldColor(f: insedit.Field, v: i32, inst: *const itf.Instrument) Rgb {
    return switch (f) {
        .name, .b_clear, .b_clear_notes => theme.text_bright,
        .nna => if (v != 0) theme.note_col else theme.text,
        .dct => if (v != 0) theme.note_col else theme.text_dim,
        .dca => if (inst.dct != 0) theme.text else theme.text_dim,
        .fadeout => if (v != 0) theme.text else theme.text_dim,
        .dfp_on => if (v == 1) theme.note_col else theme.text_dim,
        .dfp => if (inst.default_pan & 0x80 == 0) theme.vol_col else theme.text_dim,
        .rand_vol, .rand_pan => if (v != 0) theme.vol_col else theme.text_dim,
        .pps => if (v != 0) theme.vol_col else theme.text_dim,
        .ppc => if (inst.pps != 0) theme.text else theme.text_dim,
        .ifc_on, .ifr_on => if (v == 1) theme.note_col else theme.text_dim,
        .ifc => if (inst.filter_cutoff & 0x80 != 0) theme.vol_col else theme.text_dim,
        .ifr => if (inst.filter_resonance & 0x80 != 0) theme.vol_col else theme.text_dim,
        else => theme.text,
    };
}

// ---- MAP: the 120-key list ------------------------------------------

fn drawItMap(c: *TextCanvas, st: *const hud.State, inst: *const itf.Instrument, buf: []u8) void {
    const x = DETAIL_X;
    const ed = &st.iti_ed;
    const focused = st.ins_focus == .editor and ed.sub == .map and !ed.on_strip;
    c.putStr(x, ITI_TOP - 1, "KEY", theme.chan_hdr, theme.bg);
    c.putStr(x + 6, ITI_TOP - 1, "SMP", theme.chan_hdr, theme.bg);
    c.putStr(x + 12, ITI_TOP - 1, "PLAYS", theme.chan_hdr, theme.bg);
    const vis = itiMapRowsVisible(c.h);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const row = @as(usize, ed.map_scroll) + i;
        if (row >= 120) break;
        const y = ITI_TOP + i;
        const e = inst.note_map[row];
        var kb: [3]u8 = undefined;
        c.putStr(x, y, itf.noteText(@intCast(row + 1), &kb), theme.note_col, theme.bg);

        const on_row = focused and row == ed.map_row;
        // sample column
        const s_on = on_row and ed.map_col == 0;
        const s_txt: []const u8 = if (e.sample == 0)
            "---"
        else
            std.fmt.bufPrint(buf[0..8], "P{X:0>2}", .{e.sample}) catch "P??";
        const s_fg = if (s_on) theme.bg else if (e.sample == 0) theme.dots else theme.ins_col;
        if (s_on and insedit.entryEmpty(ed)) {
            c.putRepeat(x + 6, y, 4, ' ', theme.bg, theme.accent_pink);
        } else {
            c.putRepeat(x + 6, y, 4, ' ', s_fg, if (s_on) theme.accent_pink else theme.bg);
            c.putStr(x + 6, y, s_txt, s_fg, if (s_on) theme.accent_pink else theme.bg);
        }
        // the note it plays
        const n_on = on_row and ed.map_col == 1;
        var pb: [3]u8 = undefined;
        const p_txt: []const u8 = if (e.sample == 0) "---" else itf.noteText(@intCast(@as(u32, e.note) + 1), &pb);
        const n_fg = if (n_on) theme.bg else if (e.sample == 0) theme.dots else if (e.note != row) theme.accent_hot else theme.text;
        c.putRepeat(x + 12, y, 4, ' ', n_fg, if (n_on) theme.accent_pink else theme.bg);
        c.putStr(x + 12, y, p_txt, n_fg, if (n_on) theme.accent_pink else theme.bg);
        // the shift, said in semitones (only when there is one)
        if (e.sample != 0 and e.note != row) {
            const off = @as(i32, e.note) - @as(i32, @intCast(row));
            const o_txt = std.fmt.bufPrint(buf[8..20], "{s}{d}", .{
                @as([]const u8, if (off > 0) "+" else ""), off,
            }) catch "";
            c.putStr(x + 18, y, o_txt, theme.text_dim, theme.bg);
        }
    }
    // the same scrollbar the help window wears: 120 keys, vis on screen
    widgets.scrollbar(c, x + 22, ITI_TOP, vis, 120, vis, ed.map_scroll);
}

// ---- VOL / PAN / PITCH: the envelope editor (I.2c) ------------------
//
// The node LIST is the editable half (the map's model: nodes are rows,
// TICK | VALUE the columns, the pink block the cursor) and THE GRAPH is
// the pixel half beside it — the same two-layer convention as the
// waveform pane: pixels carry the light, a text RULER under them
// carries the same geometry so --dump-screen sees what a PNG shows.

/// The node list's column, incl. its scrollbar — the graph starts after.
pub const ENV_LIST_W: usize = 16;

/// Node rows that fit: from under the list header down past the graph
/// (the ruler only spans the graph's columns, so the list keeps going).
pub fn envListVisible(h: usize) usize {
    return if (h > 9) h - 9 else 1;
}

fn envRulerY(h: usize) usize {
    return h -| 5;
}

/// The graph in TEXT cells (pixels double the rows), or null when the
/// terminal is too narrow — the list alone still edits everything.
pub fn envGraphBox(cw: usize, ch: usize) ?Box {
    const x = DETAIL_X + ENV_LIST_W;
    const ry = envRulerY(ch);
    if (cw <= x + 10 or ry <= ITI_TOP + 2) return null;
    return .{ .x = x, .y = ITI_TOP, .w = cw - x - 1, .h = ry - ITI_TOP };
}

/// The tick of the last node = the graph's whole width.
fn envSpan(env: *const itf.Envelope) u32 {
    if (env.nodes == 0) return 0;
    return env.points[env.nodes - 1].tick;
}

fn drawItEnvEditor(c: *TextCanvas, st: *const hud.State, inst: *const itf.Instrument, sub: insedit.SubPage, buf: []u8) void {
    const x = DETAIL_X;
    const env = sub.env(inst).?;
    const ed = &st.iti_ed;
    const focused = st.ins_focus == .editor and !ed.on_strip;

    // ---- the flags line: what this envelope IS right now -------------
    var fx = x;
    const on_s: []const u8 = if (env.on) "ON " else "-- ";
    c.putStr(fx, ITI_TOP - 1, on_s, if (env.on) theme.note_col else theme.text_dim, theme.bg);
    fx += 4;
    const sus_s = if (env.sustain)
        std.fmt.bufPrint(buf[0..24], "SUS {d}..{d}", .{ env.sus_begin, env.sus_end }) catch "SUS"
    else
        "SUS --";
    c.putStr(fx, ITI_TOP - 1, sus_s, if (env.sustain) theme.accent else theme.text_dim, theme.bg);
    fx += sus_s.len + 3;
    const loop_s = if (env.loop)
        std.fmt.bufPrint(buf[24..48], "LOOP {d}..{d}", .{ env.loop_begin, env.loop_end }) catch "LOOP"
    else
        "LOOP --";
    c.putStr(fx, ITI_TOP - 1, loop_s, if (env.loop) theme.accent_pink else theme.text_dim, theme.bg);
    fx += loop_s.len + 3;
    // state as TEXT, not only colour — a dump cannot see a hue (GOTCHAS
    // § Verifying the UI), and 'c'/'f' deserve a visible receipt
    const carry_s: []const u8 = if (env.carry) "CARRY ON" else "CARRY --";
    c.putStr(fx, ITI_TOP - 1, carry_s, if (env.carry) theme.note_col else theme.text_dim, theme.bg);
    fx += carry_s.len + 3;
    if (sub == .pitch) {
        const filt_s: []const u8 = if (env.filter) "FILTER ON" else "FILTER --";
        c.putStr(fx, ITI_TOP - 1, filt_s, if (env.filter) theme.accent_hot else theme.text_dim, theme.bg);
        fx += filt_s.len + 3;
    }
    if (env.nodes > 0) {
        const n_s = std.fmt.bufPrint(buf[48..72], "NODE {d}/{d}", .{
            @min(ed.env.node, env.nodes - 1), env.nodes,
        }) catch "";
        if (fx + n_s.len < c.w) c.putStr(c.w - n_s.len - 1, ITI_TOP - 1, n_s, theme.text_dim, theme.bg);
    }

    // ---- the node list: the editable half ----------------------------
    c.putStr(x, ITI_TOP, "N", theme.chan_hdr, theme.bg);
    c.putStr(x + 4, ITI_TOP, "TICK", theme.chan_hdr, theme.bg);
    c.putStr(x + 10, ITI_TOP, "VAL", theme.chan_hdr, theme.bg);
    if (env.nodes == 0) {
        c.putStr(x, ITI_TOP + 2, "empty", theme.text_dim, theme.bg);
        c.putStr(x, ITI_TOP + 3, "'e' arms it", theme.text_dim, theme.bg);
        c.putStr(x, ITI_TOP + 4, "(2 nodes)", theme.text_dim, theme.bg);
    }
    const vis = envListVisible(c.h);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const row = @as(usize, ed.env.scroll) + i;
        if (row >= env.nodes) break;
        const y = ITI_TOP + 1 + i;
        const p = env.points[row];
        const on_row = focused and row == ed.env.node;
        const idx_s = std.fmt.bufPrint(buf[0..4], "{d:0>2}", .{row}) catch "??";
        c.putStr(x, y, idx_s, theme.rownum, theme.bg);
        // TICK cell (node 0's is pinned — it reads dim)
        const t_on = on_row and ed.env.col == 0;
        if (t_on and insedit.entryEmpty(ed)) {
            c.putRepeat(x + 3, y, 5, ' ', theme.bg, theme.accent_pink);
        } else {
            const t_s = std.fmt.bufPrint(buf[4..12], "{d}", .{p.tick}) catch "?";
            const t_fg = if (t_on) theme.bg else if (row == 0) theme.text_dim else theme.text;
            const t_bg = if (t_on) theme.focus_bg else theme.bg;
            c.putRepeat(x + 3, y, 5, ' ', t_fg, t_bg);
            c.putStr(x + 3 + (5 - @min(t_s.len, 5)), y, t_s[0..@min(t_s.len, 5)], t_fg, t_bg);
        }
        // VALUE cell
        const v_on = on_row and ed.env.col == 1;
        if (v_on and insedit.entryEmpty(ed)) {
            c.putRepeat(x + 9, y, 4, ' ', theme.bg, theme.accent_pink);
        } else {
            const v_s = std.fmt.bufPrint(buf[12..20], "{d}", .{p.value}) catch "?";
            const v_fg = if (v_on) theme.bg else envValColor(env, @intCast(row));
            const v_bg = if (v_on) theme.focus_bg else theme.bg;
            c.putRepeat(x + 9, y, 4, ' ', v_fg, v_bg);
            c.putStr(x + 9 + (4 - @min(v_s.len, 4)), y, v_s[0..@min(v_s.len, 4)], v_fg, v_bg);
        }
        // band edges, said in the list too (dump-visible)
        if (env.sustain and (row == env.sus_begin or row == env.sus_end))
            c.put(x + 14, y, 'S', theme.accent, theme.bg)
        else if (env.loop and (row == env.loop_begin or row == env.loop_end))
            c.put(x + 14, y, 'L', theme.accent_pink, theme.bg);
    }
    widgets.scrollbar(c, x + ENV_LIST_W - 1, ITI_TOP + 1, vis, env.nodes, vis, ed.env.scroll);

    // ---- the ruler: the graph's geometry in the text layer -----------
    if (envGraphBox(c.w, c.h)) |box| drawEnvRuler(c, st, env, box, focused, buf);
}

/// A node's value hue: in the SUSTAIN it reads accent, in the LOOP
/// pink, otherwise the vol column's blue — and everything dims when
/// the envelope is off (stored, not sounding).
fn envValColor(env: *const itf.Envelope, node: u8) Rgb {
    if (!env.on) return theme.text_dim;
    if (env.sustain and node >= env.sus_begin and node <= env.sus_end) return theme.accent;
    if (env.loop and node >= env.loop_begin and node <= env.loop_end) return theme.accent_pink;
    return theme.vol_col;
}

/// The waveform ruler's twin over envelope ticks: the loop span
/// doubled, the sustain heavy, a dot per node, and the focused node's
/// tick written underneath — the half --dump-screen can see.
fn drawEnvRuler(c: *TextCanvas, st: *const hud.State, env: *const itf.Envelope, box: Box, focused: bool, buf: []u8) void {
    const y = box.y + box.h;
    const len = envSpan(env);
    c.putRepeat(box.x, y, box.w, 0x2500, theme.sep, theme.bg); // ─
    if (env.nodes == 0) return;
    if (env.sustain and env.sus_end < env.nodes) {
        const a = frameCol(box, len, env.points[env.sus_begin].tick);
        const b = frameCol(box, len, env.points[env.sus_end].tick);
        c.putRepeat(a, y, b - a + 1, 0x2501, theme.accent, theme.bg); // ━
    }
    if (env.loop and env.loop_end < env.nodes) {
        const a = frameCol(box, len, env.points[env.loop_begin].tick);
        const b = frameCol(box, len, env.points[env.loop_end].tick);
        c.putRepeat(a, y, b - a + 1, 0x2550, theme.accent_pink, theme.bg); // ═
    }
    var i: usize = 0;
    while (i < env.nodes) : (i += 1) {
        const col = frameCol(box, len, env.points[i].tick);
        c.put(col, y, 0x2022, theme.text_bright, theme.bg); // •
    }
    // THE LIVE DOT's text twin (I.2e): the ruler wears ◆ where the
    // newest playing voice stands — the pixel dot's honest sibling, and
    // the only way ptydrive can SEE the dot move (GOTCHAS: pixels are
    // invisible to the text layer, so live state needs a text face)
    const dot_raw = st.env_dot[
        switch (st.iti_ed.sub) {
            .pan => @as(usize, 1),
            .pitch => 2,
            else => 0,
        }
    ];
    if (env.on and dot_raw != hud.ENV_DOT_NONE) {
        const col = frameCol(box, len, dot_raw);
        c.put(col, y, 0x25C6, theme.env_dot_txt, theme.bg); // ◆
    }
    // the scale: the ends always, the focused node's own tick under it
    const sy = y + 1;
    if (sy >= c.h - 2) return;
    c.putStr(box.x, sy, "0", theme.text_dim, theme.bg);
    const end_s = std.fmt.bufPrint(buf[0..12], "{d}", .{len}) catch "";
    if (end_s.len < box.w)
        c.putStr(box.x + box.w - end_s.len, sy, end_s, theme.text_dim, theme.bg);
    if (focused) {
        const node = @min(st.iti_ed.env.node, env.nodes - 1);
        const tick = env.points[node].tick;
        const s = std.fmt.bufPrint(buf[12..24], "{d}", .{tick}) catch "";
        const col = frameCol(box, len, tick);
        const sx = @min(col -| (s.len / 2), box.x + box.w -| s.len);
        c.putStr(@max(sx, box.x), sy, s, theme.accent_pink, theme.bg);
    }
}

/// One envelope's glance row: label, state, THE SPARK, then the node
/// count and flags — the same column anchors as the field grid above
/// (label at 0, value at 11), so the card reads as ONE table.
fn drawEnvLine(
    c: *TextCanvas,
    x: usize,
    y: usize,
    buf: []u8,
    label: []const u8,
    env: *const itf.Envelope,
    signed: bool,
) void {
    const on = env.on;
    c.putStr(x, y, label, if (on) theme.chan_hdr else theme.text_dim, theme.bg);
    c.putStr(x + 11, y, if (on) "ON" else "--", if (on) theme.note_col else theme.text_dim, theme.bg);
    drawEnvSpark(c, x + 15, y, env, signed, if (on) theme.env_spark else theme.env_spark_ghost);
    const s = std.fmt.bufPrint(buf, "{d} nodes{s}{s}{s}", .{
        env.nodes,
        if (env.sustain) "  sus" else "",
        if (env.loop) "  loop" else "",
        if (env.carry) "  carry" else "",
    }) catch return;
    c.putStr(x + 29, y, s, if (on) theme.text else theme.text_dim, theme.bg);
}

const SPARK_W: usize = 12;

/// THE SPARK (s40): the envelope's shape as one block glyph per cell
/// (`▁`..`█`), sampled across its full tick span. The graph pages hold
/// the editable truth — this is the trailer on the GENERAL card. An
/// OFF envelope keeps its shape in the ghost colour (the mixer's
/// ghost-bar rule: silence still shows the shape).
fn drawEnvSpark(
    c: *TextCanvas,
    x: usize,
    y: usize,
    env: *const itf.Envelope,
    signed: bool,
    col: Rgb,
) void {
    const n: usize = @max(@min(env.nodes, 25), 2);
    const last = env.points[n - 1].tick;
    var i: usize = 0;
    while (i < SPARK_W) : (i += 1) {
        const t: u16 = if (last == 0) 0 else @intCast(@as(u32, last) * i / (SPARK_W - 1));
        const raw: i32 = envValueAt(env, n, t);
        const v: u32 = @intCast(std.math.clamp(raw + @as(i32, if (signed) 32 else 0), 0, 64));
        const step: u21 = 0x2581 + @as(u21, @intCast((v * 8) / 65)); // ▁..█
        c.put(x + i, y, step, col, theme.bg);
    }
}

/// Linear value between the surrounding nodes — the shape as drawn,
/// none of the counter law's edge cases (this is a glance, not a play).
fn envValueAt(env: *const itf.Envelope, n: usize, t: u16) i32 {
    var k: usize = 0;
    while (k + 1 < n and env.points[k + 1].tick <= t) : (k += 1) {}
    if (k + 1 >= n) return env.points[n - 1].value;
    const a = env.points[k];
    const b = env.points[k + 1];
    if (b.tick <= a.tick) return a.value;
    const num: i32 = @as(i32, t) - @as(i32, a.tick);
    const den: i32 = @as(i32, b.tick) - @as(i32, a.tick);
    return @as(i32, a.value) + @divTrunc((@as(i32, b.value) - @as(i32, a.value)) * num, den);
}

// ------------------------------------------------------- THE SAMPLE EDITOR
//
// (session 16) The P## detail pane is the SWI editor's twin: the same
// focus shift out of the rack, the same pink field cursor, the same
// self-explaining line under it. What the SID side spends on three
// tables this side spends on THE WAVEFORM — the thing a sample actually
// is — drawn in the pixel layer with the loop and sustain windows shaded
// into it, and a SPLICE inset that shows the junction the ear hears
// (the frames before LOOP END meeting the frames after LOOP BEGIN).
//
// The text layer stays honest about all of it: a ruler under the wave
// carries the same markers in characters, so --dump-screen shows the
// geometry a PNG shows in light.

/// First waveform row. The box grows downward with the terminal — the
/// grid and the hint line are anchored to the BOTTOM, so a taller
/// window is a bigger waveform, not more empty space.
pub const WAVE_Y: usize = 5;

/// How many frames the splice inset shows on each side of the junction.
pub const SPLICE_FRAMES: i64 = 64;

/// A box in TEXT cells. The pixel layer doubles the rows (half-blocks),
/// so px = x, py = y * 2.
pub const Box = struct { x: usize, y: usize, w: usize, h: usize };

fn rulerY(h: usize) usize {
    return h -| 11;
}

/// Screen row of a parameter-grid row: the NAME shares the title row,
/// the rest hang off the bottom above THE BOTTOM ROW (XXXI), which
/// takes the pane's last content row with a blank line over it.
fn smpRowY(h: usize, row: usize) usize {
    return if (row == 0) DETAIL_TOP else (h -| 9) + row;
}

/// ... and THE BOTTOM ROW's own: the last row content may use.
fn smpRareY(h: usize) usize {
    return h -| 3;
}

/// What the waveform pane shows right now: the overview always, plus the
/// splice inset while the cursor sits on a loop point (which is exactly
/// when you want to see whether the two ends meet).
pub const WaveLayout = struct {
    over: Box,
    splice: ?Box = null,
    /// The splice belongs to the SUSTAIN window rather than the loop.
    sus: bool = false,
};

pub fn waveLayout(st: *const hud.State, cw: usize, ch: usize) ?WaveLayout {
    const smp = st.smpSel() orelse return null;
    if (cw <= DETAIL_X + 12 or ch < 18) return null;
    const ry = rulerY(ch);
    if (ry <= WAVE_Y + 1) return null;
    var lay = WaveLayout{ .over = .{
        .x = DETAIL_X,
        .y = WAVE_Y,
        .w = cw - DETAIL_X - 1,
        .h = ry - WAVE_Y,
    } };
    if (smpedit.frames(smp) == 0) return lay;
    // the inset appears only for a real window — an empty one has no
    // junction to show, and the hint line is already saying so
    const f = smpedit.slotOf(st.smp_ed.cur.idx).f;
    const sus = switch (f) {
        .sus_begin, .sus_end, .sus_mode => true,
        else => false,
    };
    const shows = st.ins_focus == .editor and switch (f) {
        .loop_begin, .loop_end, .loop_mode, .sus_begin, .sus_end, .sus_mode => true,
        else => false,
    };
    if (!shows) return lay;
    const b = if (sus) smp.sus_begin else smp.loop_begin;
    const e = if (sus) smp.sus_end else smp.loop_end;
    if (e <= b) return lay;
    const sw = @min(@as(usize, 24), lay.over.w / 3);
    if (sw < 8) return lay;
    lay.over.w -= sw + 2;
    lay.splice = .{ .x = DETAIL_X + lay.over.w + 2, .y = WAVE_Y, .w = sw, .h = lay.over.h };
    lay.sus = sus;
    return lay;
}

/// Frame -> column inside a box (the overview's one mapping, shared by
/// the ruler and the pixels so a marker can never sit one column off
/// from the light behind it).
fn frameCol(box: Box, len: u32, frame: u32) usize {
    if (len == 0 or box.w == 0) return box.x;
    const f = @min(frame, len);
    return box.x + @min(@as(usize, @intCast(@as(u64, f) * (box.w - 1) / len)), box.w - 1);
}

fn drawSmpDetail(c: *TextCanvas, st: *const hud.State, idx: usize) void {
    var buf: [160]u8 = undefined;
    const m = st.module.?;
    const smp = &m.samples[idx];
    const x = DETAIL_X;
    const w = c.w;
    const h = c.h;
    const focused = st.ins_focus == .editor;

    // ---- title row: the name IS a field, and says so (s108) ----------
    c.putStr(x, 2, "NAME", theme.text_dim, theme.bg);
    sfield(c, st, .name, smp, &buf);
    c.putStr(x + SMP_KIND_DX, 2, "PCM SAMPLE", theme.text_dim, theme.bg);
    drawSlotSource(c, 2, slotSrcX(
        &screens.SLOT_BTNS_SMP,
        SMP_BTN_DX,
        w,
        srcTail(smp.filename, st.dirty),
    ), smp.filename, st.dirty);
    const len = smpedit.frames(smp);
    line(c, x, 3, &buf, "{d} frames  {d:.3}s  {s}-BIT {s}{s}", .{
        len,
        smpedit.seconds(smp, len),
        @as([]const u8, if (smp.flags.bits16) "16" else "8"),
        @as([]const u8, if (smp.channels == 2) "STEREO" else "MONO"),
        @as([]const u8, if (m.flags.instruments) "" else "   (SAMPLES mode: play it by its P## number)"),
    });

    // ---- the waveform: pixels below, geometry here -------------------
    if (waveLayout(st, w, h)) |lay| {
        if (len == 0) {
            c.putStr(x, WAVE_Y + 1, "(this slot carries no PCM)", theme.text_dim, theme.bg);
        } else {
            drawRuler(c, st, smp, lay);
        }
    }

    // ---- the parameter grid ------------------------------------------
    c.putStr(x, smpRowY(h, 1), "C5", theme.chan_hdr, theme.bg);
    c.putStr(x + 10, smpRowY(h, 1), "Hz", theme.text_dim, theme.bg);
    c.putStr(x + 14, smpRowY(h, 1), "VOL", theme.chan_hdr, theme.bg);
    c.putStr(x + 22, smpRowY(h, 1), "SVOL", theme.chan_hdr, theme.bg);
    c.putStr(x + 31, smpRowY(h, 1), "PAN", theme.chan_hdr, theme.bg);
    c.putStr(x, smpRowY(h, 2), "LOOP", theme.chan_hdr, theme.bg);
    c.putStr(x + 24, smpRowY(h, 2), "..", theme.text_dim, theme.bg);
    c.putStr(x, smpRowY(h, 3), "SUS", theme.chan_hdr, theme.bg);
    c.putStr(x + 24, smpRowY(h, 3), "..", theme.text_dim, theme.bg);
    c.putStr(x, smpRowY(h, 4), "VIB", theme.chan_hdr, theme.bg);
    c.putStr(x + 16, smpRowY(h, 4), "depth", theme.text_dim, theme.bg);
    c.putStr(x + 26, smpRowY(h, 4), "speed", theme.text_dim, theme.bg);
    c.putStr(x + 36, smpRowY(h, 4), "sweep", theme.text_dim, theme.bg);
    inline for (comptime std.enums.values(smpedit.Field)) |f| {
        if (f != .name and btnIdx(smpedit.RARE_BTN_FIELDS[0..], f) == null) sfield(c, st, f, smp, &buf);
    }
    drawRareRow(c, smpRareY(h), if (focused)
        btnIdx(smpedit.RARE_BTN_FIELDS[0..], smpedit.slotOf(st.smp_ed.cur.idx).f)
    else
        null);

    // ---- what the value under the cursor DOES ------------------------
    c.endContent(); // XVIII.h: the hint is furniture, not the pane's floor
    if (focused) {
        var hint: [200]u8 = undefined;
        const text = smpedit.describe(smp, &st.smp_ed, &hint);
        c.put(x, h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        const room = w -| (x + 2);
        c.putStr(x + 2, h - 2, text[0..@min(text.len, room)], theme.text, theme.bg);
    } else {
        const tx = drawRackVerbs(c, x, h - 2, true);
        c.putStr(tx, h - 2, "SH+SPACE all off", theme.text_dim, theme.bg);
    }
}

/// The ruler: the sample's whole length as one line of characters, with
/// the loop span doubled, the sustain span heavy, and the frame number
/// of whichever marker the cursor is on written underneath. It is the
/// waveform's geometry in the TEXT layer — the half a PNG cannot show
/// and --dump-screen can.
fn drawRuler(c: *TextCanvas, st: *const hud.State, smp: *const itf.Sample, lay: WaveLayout) void {
    var buf: [64]u8 = undefined;
    const h = c.h;
    const y = rulerY(h);
    const box = lay.over;
    const len = smpedit.frames(smp);
    c.putRepeat(box.x, y, box.w, 0x2500, theme.sep, theme.bg); // ─
    const cur = smpedit.slotOf(st.smp_ed.cur.idx).f;
    const focused = st.ins_focus == .editor;

    // sustain first: the loop is the louder mark and wins a shared column
    if (smp.flags.sustain and smp.sus_end > smp.sus_begin) {
        const a = frameCol(box, len, smp.sus_begin);
        const b = frameCol(box, len, smp.sus_end);
        c.putRepeat(a, y, b - a + 1, 0x2501, theme.accent, theme.bg); // ━
        c.put(a, y, 'S', markColor(focused and cur == .sus_begin, false), theme.bg);
        c.put(b, y, 'S', markColor(focused and cur == .sus_end, false), theme.bg);
    }
    if (smp.flags.loop and smp.loop_end > smp.loop_begin) {
        const a = frameCol(box, len, smp.loop_begin);
        const b = frameCol(box, len, smp.loop_end);
        c.putRepeat(a, y, b - a + 1, 0x2550, theme.accent_pink, theme.bg); // ═
        c.put(a, y, 'L', markColor(focused and cur == .loop_begin, true), theme.bg);
        c.put(b, y, 'L', markColor(focused and cur == .loop_end, true), theme.bg);
    }

    // the scale line: the ends always, the FOCUSED marker's own frame
    // number under it (one number, where you are looking)
    const sy = y + 1;
    if (sy >= h - 3) return;
    c.putStr(box.x, sy, "0", theme.text_dim, theme.bg);
    const end_s = std.fmt.bufPrint(&buf, "{d}", .{len}) catch "";
    if (end_s.len < box.w)
        c.putStr(box.x + box.w - end_s.len, sy, end_s, theme.text_dim, theme.bg);
    if (focused) {
        const v: ?u32 = switch (cur) {
            .loop_begin => smp.loop_begin,
            .loop_end => smp.loop_end,
            .sus_begin => smp.sus_begin,
            .sus_end => smp.sus_end,
            else => null,
        };
        if (v) |fr| {
            const s = std.fmt.bufPrint(&buf, "{d}", .{fr}) catch "";
            const col = frameCol(box, len, fr);
            const sx = @min(col -| (s.len / 2), box.x + box.w - s.len);
            c.putStr(@max(sx, box.x), sy, s, theme.accent_pink, theme.bg);
        }
    }
    if (lay.splice) |sp| {
        const lbl: []const u8 = if (lay.sus) "SUS SPLICE" else "LOOP SPLICE";
        if (lbl.len <= sp.w)
            c.putStr(sp.x + (sp.w - lbl.len) / 2, sy, lbl, theme.text_dim, theme.bg);
        c.putRepeat(sp.x, y, sp.w, 0x2500, theme.sep, theme.bg);
        c.put(sp.x + sp.w / 2, y, 0x253C, theme.accent_hot, theme.bg); // ┼
    }
}

fn markColor(focused: bool, loop: bool) Rgb {
    if (focused) return theme.text_bright;
    return if (loop) theme.accent_pink else theme.accent;
}

/// Where a sample field draws, relative to the detail pane's left edge.
/// One table drives the pixels and the cursor, as on the SID side.
const SMP_KIND_DX: usize = LABEL_DX + 27; // past the 25-wide name field
const SMP_BTN_DX: usize = SMP_KIND_DX + 12; // ... and past "PCM SAMPLE"

fn smpRectOf(f: smpedit.Field) Rect {
    return switch (f) {
        .name => .{ .dx = LABEL_DX, .row = 0, .w = 25 },
        .b_clear, .b_clear_notes, .b_load, .b_save, .b_edit, .b_osc => .{ .dx = 0, .row = 0, .w = 0 },
        .b_sheet => .{ .dx = 0, .row = 0, .w = 0 }, // drawn by drawRareRow

        .c5speed => .{ .dx = 3, .row = 1, .w = 6 },
        .vol => .{ .dx = 18, .row = 1, .w = 2 },
        .global_vol => .{ .dx = 27, .row = 1, .w = 2 },
        .pan_on => .{ .dx = 35, .row = 1, .w = 2 },
        .pan => .{ .dx = 38, .row = 1, .w = 2 },

        .loop_mode => .{ .dx = 6, .row = 2, .w = 8 },
        .loop_begin => .{ .dx = 16, .row = 2, .w = 8 },
        .loop_end => .{ .dx = 27, .row = 2, .w = 8 },

        .sus_mode => .{ .dx = 6, .row = 3, .w = 8 },
        .sus_begin => .{ .dx = 16, .row = 3, .w = 8 },
        .sus_end => .{ .dx = 27, .row = 3, .w = 8 },

        .vib_type => .{ .dx = 6, .row = 4, .w = 8 },
        .vib_depth => .{ .dx = 22, .row = 4, .w = 2 },
        .vib_speed => .{ .dx = 32, .row = 4, .w = 2 },
        .vib_sweep => .{ .dx = 42, .row = 4, .w = 3 },
    };
}

/// One sample field: right-aligned value in its rect, pink block when
/// focused (the pattern editor's cursor, everywhere it goes).
fn sfield(
    c: *TextCanvas,
    st: *const hud.State,
    f: smpedit.Field,
    smp: *const itf.Sample,
    buf: []u8,
) void {
    if (btnIdx(smpedit.SLOT_BTN_FIELDS[0..], f)) |bi| {
        // the sample pane's OWN set (M40's [EDIT] rides here; the SWI
        // pane keeps drawing SLOT_BTNS_FILE — never grow the shared one)
        const BTNS: []const screens.SlotBtn = &screens.SLOT_BTNS_SMP;
        // past "PCM SAMPLE"; the free row is 5 (the waveform starts at 6)
        return drawSlotBtn(c, slotBtnRect(BTNS, bi, SMP_BTN_DX, 2, 4, c.w, srcTail(
            smp.filename,
            st.dirty,
        )), BTNS[bi], st.ins_focus == .editor and
            smpedit.slotOf(st.smp_ed.cur.idx).f == f, f == .b_osc and st.osc_open);
    }
    const r = smpRectOf(f);
    const x = DETAIL_X + r.dx;
    const y = smpRowY(c.h, r.row);
    const v = smpedit.value(smp, f);
    const text: []const u8 = switch (f) {
        .name => smp.name,
        .b_clear, .b_clear_notes, .b_load, .b_save, .b_edit => "",
        .pan_on => if (v == 1) "ON" else "--",
        .loop_mode, .sus_mode => switch (v) {
            0 => "OFF",
            1 => "FORWARD",
            else => "PINGPONG",
        },
        .vib_type => switch (v) {
            0 => "SINE",
            1 => "RAMPDOWN",
            2 => "SQUARE",
            else => "RANDOM",
        },
        else => std.fmt.bufPrint(buf, "{d}", .{v}) catch "?",
    };
    const active = st.ins_focus == .editor and
        smpedit.slotOf(st.smp_ed.cur.idx).f == f;
    // a box BKSP emptied draws empty — the value it used to hold is
    // gone, and showing a leftover 0 would read as a digit to type
    // behind (m64's catch)
    if (active and smpedit.entryEmpty(&st.smp_ed)) {
        c.putRepeat(x, y, r.w, ' ', theme.bg, theme.accent_pink);
        return;
    }
    const fg = if (active) theme.bg else smpFieldColor(f, v, smp);
    const bg = if (active) theme.focus_bg else theme.bg;
    const n = @min(text.len, r.w);
    c.putRepeat(x, y, r.w, ' ', fg, bg);
    // numbers sit right in their box (a column of frame counts must line
    // up); text and switches read from the left
    const left = switch (f) {
        .name, .pan_on, .loop_mode, .sus_mode, .vib_type => true,
        else => false,
    };
    c.putStr(if (left) x else x + r.w - n, y, text[0..n], fg, bg);
    if (active and f == .name and st.text_edit)
        widgets.valueChip(c, x, y, r.w, text[0..@min(n, st.smp_ed.name_len)], true, true);
}

/// A value that is DOING something reads bright; one that is only stored
/// recedes — the loop points of a disarmed loop, a pan that is switched
/// off, a vibrato with no depth.
fn smpFieldColor(f: smpedit.Field, v: u32, smp: *const itf.Sample) Rgb {
    return switch (f) {
        .name => theme.text_bright,
        .pan_on => if (v == 1) theme.note_col else theme.text_dim,
        .pan => if (smp.default_pan & 0x80 != 0) theme.vol_col else theme.text_dim,
        .loop_mode, .sus_mode => if (v != 0) theme.note_col else theme.text_dim,
        .loop_begin, .loop_end => if (smp.flags.loop) theme.accent_pink else theme.text_dim,
        .sus_begin, .sus_end => if (smp.flags.sustain) theme.accent else theme.text_dim,
        .vib_type, .vib_speed, .vib_sweep => if (smp.vib_depth != 0) theme.vol_col else theme.text_dim,
        .vib_depth => if (v != 0) theme.vol_col else theme.text_dim,
        else => theme.text,
    };
}

// ------------------------------------------------------- waveform pixels
//
// The neon half. Nothing here is decoration: the shaded spans ARE the
// loop and sustain windows, the bright columns ARE the marker frames,
// and the inset IS the junction the mixer will play — end-1 on the left
// of the seam, begin on its right, so a click you can hear is a step you
// can see.

pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (st.page() != .instruments) return;
    const cw: usize = @intCast(f.w);
    // XVIII: the same shorter pane the TEXT pass drew into, or the
    // waveform and its own ruler would disagree by the band's height
    const ch: usize = st.oscPaneH(cw, @intCast(@divTrunc(f.h, 2)));
    // an I## on an envelope page: the graph editor's light (I.2c)
    if (st.itiSel()) |inst| {
        if (st.iti_ed.sub.env(inst)) |env| {
            if (envGraphBox(cw, ch)) |box| drawEnvGraph(f, st, env, st.iti_ed.sub, box);
        }
        return;
    }
    const smp = st.smpSel() orelse return;
    const lay = waveLayout(st, cw, ch) orelse return;
    if (smpedit.frames(smp) == 0) return;
    const cur = smpedit.slotOf(st.smp_ed.cur.idx).f;
    const focused = st.ins_focus == .editor;
    drawOverview(f, smp, lay.over, if (focused) cur else null);
    if (lay.splice) |sp| drawSplice(f, smp, sp, lay.sus);
}

// ------------------------------------------------ the envelope's light
//
// The same discipline as the waveform: the band washes ARE the loop
// and sustain windows, the STROKE carries the glow (a filled shape
// loses its hue — GOTCHAS § movy), and the ramp is the logo's own,
// driven by |value| so a quiet envelope sits in the dark pink and a
// full-level one crests into ice. An OFF envelope recedes whole.

/// value -> pixel row. VOL's floor is the box bottom; PAN/PITCH are
/// signed, so their zero line is the middle.
fn envValRow(sub: insedit.SubPage, py: i32, ph: i32, value: i32) i32 {
    if (sub == .vol) {
        const span: i32 = @max(ph - 1, 1);
        return py + (ph - 1) - @divTrunc(value * span, 64);
    }
    const mid = py + @divTrunc(ph, 2);
    const half: i32 = @max(@divTrunc(ph, 2) - 1, 1);
    return mid - @divTrunc(value * half, 32);
}

/// |value| as 0..1 for the ramp.
fn envLevel(sub: insedit.SubPage, value: i32) f32 {
    const range: f32 = if (sub == .vol) 64.0 else 32.0;
    return @min(@abs(@as(f32, @floatFromInt(value))) / range, 1.0);
}

fn drawEnvGraph(f: *movy.Frame, st: *const hud.State, env: *const itf.Envelope, sub: insedit.SubPage, box: Box) void {
    const px: i32 = @intCast(box.x);
    const py: i32 = @intCast(box.y * 2);
    const pw: i32 = @intCast(box.w);
    const ph: i32 = @intCast(box.h * 2);
    f.rect(px, py, pw, ph, theme.WAVE_SLOT);
    if (env.nodes == 0) return;
    const len = envSpan(env);
    const dim: f32 = if (env.on) 1.0 else theme.env_dim;

    // the windows, behind the stroke (loop wins a shared column)
    if (env.sustain and env.sus_end < env.nodes)
        shadeSpan(f, box, len, env.points[env.sus_begin].tick, env.points[env.sus_end].tick, theme.WAVE_SUS_BG.scale(dim));
    if (env.loop and env.loop_end < env.nodes)
        shadeSpan(f, box, len, env.points[env.loop_begin].tick, env.points[env.loop_end].tick, theme.WAVE_LOOP_BG.scale(dim));

    // the zero line
    const base_y = envValRow(sub, py, ph, 0);
    f.hline(px, base_y, pw, theme.WAVE_BASE.scale(dim));

    // the band edges wear the waveform's marker vocabulary: sustain
    // dashed, loop solid — texture as well as hue
    if (env.sustain and env.sus_end < env.nodes) {
        marker(f, box, len, env.points[env.sus_begin].tick, theme.WAVE_MARK_SUS.scale(dim), false, true);
        marker(f, box, len, env.points[env.sus_end].tick, theme.WAVE_MARK_SUS.scale(dim), false, true);
    }
    if (env.loop and env.loop_end < env.nodes) {
        marker(f, box, len, env.points[env.loop_begin].tick, theme.WAVE_MARK.scale(dim), false, false);
        marker(f, box, len, env.points[env.loop_end].tick, theme.WAVE_MARK.scale(dim), false, false);
    }

    // THE STROKE: node to node, the glow riding the line itself
    var k: usize = 0;
    while (k + 1 < env.nodes) : (k += 1) {
        const x0: i32 = @intCast(frameCol(box, len, env.points[k].tick));
        const x1: i32 = @intCast(frameCol(box, len, env.points[k + 1].tick));
        const y0 = envValRow(sub, py, ph, env.points[k].value);
        const y1 = envValRow(sub, py, ph, env.points[k + 1].value);
        const v0: f32 = envLevel(sub, env.points[k].value);
        const v1: f32 = envLevel(sub, env.points[k + 1].value);
        strokeSeg(f, x0, y0, x1, y1, v0, v1, dim);
    }

    // the nodes: small ticks standing in the line; the cursor's goes
    // hot and takes the strongest glow on the page
    const focused = st.ins_focus == .editor and !st.iti_ed.on_strip;
    const cur_node: usize = @min(st.iti_ed.env.node, env.nodes - 1);
    k = 0;
    while (k < env.nodes) : (k += 1) {
        const nx: i32 = @intCast(frameCol(box, len, env.points[k].tick));
        const ny = envValRow(sub, py, ph, env.points[k].value);
        const hot = focused and k == cur_node;
        const col = if (hot) theme.WAVE_SEAM else theme.ENV_NODE.scale(dim);
        const r: i32 = if (hot) 2 else 1;
        f.vline(nx, ny - r, r * 2 + 1, col);
        f.gvline(nx, ny - r, r * 2 + 1, col.scale(if (hot) theme.env_glow_node else theme.env_glow_stroke));
    }

    // THE LIVE DOT (I.2e): where the newest playing voice of this
    // instrument stands on the curve RIGHT NOW — jam a note, nudge a
    // node, watch the dot ride the shape. Fed by one atomic per
    // envelope (player.env_pos_pub -> hud.env_dot); pixels only, so
    // the --shot twin synthesizes it and dumps simply never see one.
    const dot_raw = st.env_dot[
        switch (sub) {
            .pan => @as(usize, 1),
            .pitch => 2,
            else => 0,
        }
    ];
    if (env.on and dot_raw != hud.ENV_DOT_NONE) {
        const dtick: u16 = @intCast(@min(dot_raw, envSpan(env)));
        const dx: i32 = @intCast(frameCol(box, len, dtick));
        const dy = envValRow(sub, py, ph, std.math.clamp(envedit.valueAt(env, dtick), -64, 64));
        f.vline(dx, dy - 1, 3, theme.ENV_DOT);
        f.px(dx - 1, dy, theme.ENV_DOT);
        f.px(dx + 1, dy, theme.ENV_DOT);
        f.gvline(dx, dy - 2, 5, theme.ENV_DOT.scale(theme.env_glow_dot));
    }
}

/// One segment of the stroke, stepped along its longer axis so the
/// line stays continuous, the ramp interpolating between its ends.
fn strokeSeg(f: *movy.Frame, x0: i32, y0: i32, x1: i32, y1: i32, v0: f32, v1: f32, dim: f32) void {
    const dx = x1 - x0; // ticks are monotonic: never negative
    const dy = y1 - y0;
    const steps: i32 = @max(@max(dx, @as(i32, @intCast(@abs(dy)))), 1);
    var i: i32 = 0;
    while (i <= steps) : (i += 1) {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const xx = x0 + @divTrunc(dx * i, steps);
        const yy = y0 + @divTrunc(dy * i, steps);
        const col = theme.waveRamp(v0 + (v1 - v0) * t).scale(dim);
        f.px(xx, yy, col);
        f.gpx(xx, yy, col.scale(theme.env_glow_stroke));
    }
}

/// The whole sample at a glance: a slot, the loop and sustain spans
/// washed into it, the peak envelope, and the marker columns.
fn drawOverview(f: *movy.Frame, smp: *const itf.Sample, box: Box, cur: ?smpedit.Field) void {
    const len = smpedit.frames(smp);
    const px: i32 = @intCast(box.x);
    const py: i32 = @intCast(box.y * 2);
    const pw: i32 = @intCast(box.w);
    const ph: i32 = @intCast(box.h * 2);
    f.rect(px, py, pw, ph, theme.WAVE_SLOT);

    // the windows, behind the wave
    if (smp.flags.sustain and smp.sus_end > smp.sus_begin)
        shadeSpan(f, box, len, smp.sus_begin, smp.sus_end, theme.WAVE_SUS_BG);
    if (smp.flags.loop and smp.loop_end > smp.loop_begin)
        shadeSpan(f, box, len, smp.loop_begin, smp.loop_end, theme.WAVE_LOOP_BG);

    const mid = py + @divTrunc(ph, 2);
    f.hline(px, mid, pw, theme.WAVE_BASE);

    const half: f32 = @floatFromInt(@max(@divTrunc(ph, 2) - 1, 1));
    var i: i32 = 0;
    while (i < pw) : (i += 1) {
        const a: u32 = @intCast(@divTrunc(@as(u64, @intCast(i)) * len, @as(u64, @intCast(pw))));
        const b: u32 = @intCast(@divTrunc(@as(u64, @intCast(i + 1)) * len, @as(u64, @intCast(pw))));
        const p = smpedit.peak(smp, a, b);
        const hpx: i32 = @intFromFloat(@round(p * half));
        const col = theme.waveRamp(p);
        if (hpx <= 0) {
            f.px(px + i, mid, col);
            f.gpx(px + i, mid, col.scale(theme.wave_glow_rim));
            continue;
        }
        f.vline(px + i, mid - hpx, hpx * 2 + 1, col);
        // the ENVELOPE EDGE carries the light, not the slab — see
        // theme.wave_glow_body for why a filled shape that glows from
        // its own interior loses its hue at the top of the ramp
        f.gvline(px + i, mid - hpx, hpx * 2 + 1, col.scale(theme.wave_glow_body));
        const rim = col.scale(theme.wave_glow_rim + theme.wave_glow_rim_amp * p);
        f.gpx(px + i, mid - hpx, rim);
        f.gpx(px + i, mid + hpx, rim);
    }

    if (smp.flags.sustain and smp.sus_end > smp.sus_begin) {
        marker(f, box, len, smp.sus_begin, theme.WAVE_MARK_SUS, cur == .sus_begin, true);
        marker(f, box, len, smp.sus_end, theme.WAVE_MARK_SUS, cur == .sus_end, true);
    }
    if (smp.flags.loop and smp.loop_end > smp.loop_begin) {
        marker(f, box, len, smp.loop_begin, theme.WAVE_MARK, cur == .loop_begin, false);
        marker(f, box, len, smp.loop_end, theme.WAVE_MARK, cur == .loop_end, false);
    }
}

fn shadeSpan(f: *movy.Frame, box: Box, len: u32, a: u32, b: u32, c: theme.V3) void {
    const x0 = frameCol(box, len, a);
    const x1 = frameCol(box, len, b);
    f.rect(
        @intCast(x0),
        @intCast(box.y * 2),
        @intCast(x1 - x0 + 1),
        @intCast(box.h * 2),
        c,
    );
}

/// A marker line. The LOOP's is solid and the SUSTAIN's is dashed —
/// texture, not just hue, because the wave now runs the whole logo ramp
/// and a marker can end up standing in its own color. (It also says
/// something true: the sustain window is the temporary one.)
fn marker(f: *movy.Frame, box: Box, len: u32, frame: u32, c: theme.V3, hot: bool, dashed: bool) void {
    const x: i32 = @intCast(frameCol(box, len, frame));
    const y: i32 = @intCast(box.y * 2);
    const h: i32 = @intCast(box.h * 2);
    const col = if (hot) theme.WAVE_SEAM else c;
    if (dashed) {
        var i: i32 = 0;
        while (i < h) : (i += 1) {
            if (@mod(i, 3) == 2) continue; // 2 lit, 1 dark
            f.px(x, y + i, col);
        }
    } else f.vline(x, y, h, col);
    f.gvline(x, y, h, col.scale(if (hot) 0.30 else 0.12));
}

/// The junction, magnified: the last frames before the loop's END on the
/// left of the seam, the first frames after its BEGIN on the right. That
/// pair IS what the mixer splices together every time round, so a step
/// across the seam is the click, drawn.
///
/// Traced min-to-max per column and joined to its neighbour, the way a
/// sampler draws a zoom — isolated dots at this scale read as noise, and
/// the whole point is to see one continuous line, or the break in it.
fn drawSplice(f: *movy.Frame, smp: *const itf.Sample, box: Box, sus: bool) void {
    const b = if (sus) smp.sus_begin else smp.loop_begin;
    const e = if (sus) smp.sus_end else smp.loop_end;
    const px: i32 = @intCast(box.x);
    const py: i32 = @intCast(box.y * 2);
    const pw: i32 = @intCast(box.w);
    const ph: i32 = @intCast(box.h * 2);
    f.rect(px, py, pw, ph, theme.WAVE_SLOT);
    const mid = py + @divTrunc(ph, 2);
    f.hline(px, mid, pw, theme.WAVE_BASE);

    const half_w = @max(@divTrunc(pw, 2), 1);
    const len = smpedit.frames(smp);
    var prev: ?[2]i32 = null;
    var i: i32 = 0;
    while (i < pw) : (i += 1) {
        // left of the seam ends ON the loop's last frame, right of it
        // starts on its first — the two the mixer actually joins
        const side_w = if (i < half_w) half_w else pw - half_w;
        const j: i64 = if (i < half_w) i else i - half_w;
        const base: i64 = if (i < half_w) @as(i64, e) - SPLICE_FRAMES else @as(i64, b);
        const f0 = base + @divTrunc(j * SPLICE_FRAMES, side_w);
        const f1 = base + @divTrunc((j + 1) * SPLICE_FRAMES, side_w);
        const cell = spliceColumn(smp, f0, @max(f1, f0 + 1), len, mid, ph);
        if (cell) |c| {
            var top = c[0];
            var bot = c[1];
            if (prev) |p| { // join to the neighbour: one line, not dots
                top = @min(top, @divTrunc(p[0] + c[0], 2));
                bot = @max(bot, @divTrunc(p[1] + c[1], 2));
            }
            const amp = @as(f32, @floatFromInt(@max(mid - top, bot - mid))) /
                @as(f32, @floatFromInt(@max(@divTrunc(ph, 2), 1)));
            const col = theme.waveRamp(amp);
            f.vline(px + i, top, bot - top + 1, col);
            f.gvline(px + i, top, bot - top + 1, col.scale(0.08));
            prev = c;
        } else prev = null;
    }
    f.vline(px + half_w, py, ph, theme.WAVE_SEAM);
    f.gvline(px + half_w, py, ph, theme.WAVE_SEAM.scale(0.22));
}

/// One splice column as {top, bottom} pixel rows (min/max of its frames
/// around the zero line), or null when the window falls outside the PCM.
fn spliceColumn(
    smp: *const itf.Sample,
    f0: i64,
    f1: i64,
    len: u32,
    mid: i32,
    ph: i32,
) ?[2]i32 {
    const nch: usize = if (smp.channels == 2) 2 else 1;
    const half: f32 = @floatFromInt(@max(@divTrunc(ph, 2) - 1, 1));
    var lo: f32 = 1e9;
    var hi: f32 = -1e9;
    var p = @max(f0, 0);
    while (p < f1 and p < len) : (p += 1) {
        const s: f32 = @as(f32, @floatFromInt(smp.data[@as(usize, @intCast(p)) * nch])) / 32768.0;
        lo = @min(lo, s);
        hi = @max(hi, s);
    }
    if (hi < lo) return null;
    const top = mid - @as(i32, @intFromFloat(@round(hi * half)));
    const bot = mid - @as(i32, @intFromFloat(@round(lo * half)));
    return .{ @min(top, bot), @max(top, bot) };
}

// ----------------------------------------------------------- DUST detail
//
// XIII.b — THE PATCH FACES. The same anatomy as every other detail pane
// in this program: a selector STRIP that is a cursor stop, a field grid
// or a table zone under it, and one line at the bottom that says in
// plain language what the cursor is standing on. `dustedit` owns every
// rule; this draws them.
//
// THE FOUR TABLES SIDE BY SIDE, each with its OWN viewport (m64's call,
// §6.2) — the SWI editor's three-column idiom with a fourth column and
// independent scrolling, because four playheads sitting at different
// rows IS the concept and a shared scroll would hide it.

const DUST_STRIP_Y: usize = DETAIL_TOP;
/// One table column's stride. THIRTEEN is the 80-column floor's answer
/// (four of them plus the row numbers fit the 55-column pane exactly);
/// where the pane can afford the SWI editor's own 19 it takes it, and
/// spends the difference on the wave column's 8-slot mnemonic — the tell
/// that says which bits a control byte actually set.
const DTAB_W_NARROW: usize = 13;
const DTAB_W_WIDE: usize = 19;
const DTAB_TOP: usize = 4; // the first header line

/// THE HEADER GRID's own column anchors (s108, m64's ask: *"in general
/// we want that ui elements are more horizontally aligned"*). A table's
/// header is a GRID — three stops per line — so its lines share a left
/// edge, a middle stop and a right edge instead of each ending wherever
/// its own text happened to run out. Twelve columns, in both banks:
///
///     50   Hz  fwd
///     L03  02 - 02
///     OFS 00 00 00      (DUST only — three voices, three offsets)
///
/// `HEAD_W` stays one short of `DTAB_W_NARROW` so the 80-column floor
/// keeps a gap between one table column and the next.
const HEAD_C1: usize = 5; // the unit / the loop's first number
const HEAD_C2: usize = 9; // the direction
const HEAD_W: usize = 12; // ... and the block's right edge

/// The shortest window that can afford the D## VOICE face's three
/// blank lines (s108). The tight page is fourteen rows from `DTAB_TOP`;
/// the airy one is seventeen, and it must still leave a line of air
/// above the hint at `h - 2` — so 4 + 16 + 2 <= h - 2 (XXVIII A5).
const DUST_VOICE_AIR_H: usize = 24;

fn dtabW(w: usize) usize {
    const pane = w -| DETAIL_X;
    return if (pane >= DTAB_W_WIDE * dustm.TABLES) DTAB_W_WIDE else DTAB_W_NARROW;
}

/// XIII/XIV — THE SYNTH BANNER (s108, m64's ask: *"can we write DUST or
/// DUSK on their instrument detail page in pink ... so it is very clear
/// what this page shows"*). The two banks wear the same furniture, the
/// same four faces and the same grids: the word left of the face strip
/// is the one thing on the pane that says WHICH SYNTH you are dialling.
/// Pink, because that is this UI's colour for "you are here".
/// ... and it is THE FIRST THING TO GO when the row runs out: the slot
/// chip beside it is a CONTROL and a cursor stop (`Zone.syn`), and a
/// stop you can reach but not see is the defect s92 fixed. At the
/// 80-column floor the strip row is exactly the pre-s108 one.
const BANNER_DX: usize = 6; // "DUST" + two columns of air

/// What a bank's face strip takes: each label with a column of padding
/// either side and one of air, plus one more (the gap before [OSC]). A
/// BANK'S OWN SUM since XXX.2b: DUST's fifth face, FM, made the two
/// strips different widths (DUSK's four are 32, DUST's five 37).
fn stripFacesW(comptime F: type) usize {
    comptime var n: usize = 1;
    inline for (comptime std.enums.values(F)) |f| n += comptime f.label().len + 3;
    return n;
}
const DUST_OSC_DX: usize = stripFacesW(dustedit.Face);
const DUSK_OSC_DX: usize = stripFacesW(duskedit.Face);

/// How far the face strip is pushed over on THIS width: the banner's
/// columns when the right-hand block still fits after them, else none
/// at all. `strip` is everything the LEFT side takes — the four faces
/// and [OSC] beside them.
fn synthBannerDx(x: usize, strip: usize, chip: usize, w: usize) usize {
    return if (x + BANNER_DX + strip + chip + 1 < w) BANNER_DX else 0;
}

fn drawSynthBanner(c: *TextCanvas, x: usize, name: []const u8) void {
    c.putStr(x, DUST_STRIP_Y, name, theme.accent_pink, theme.bg);
}

/// XVIII.h — the D##/K## pane's [OSC]. The two synth faces have no slot
/// button row (their title row IS the face strip), so the scope's chip
/// joins the strip as one more STOP: `Zone.osc`, one RIGHT past MACRO
/// — m64's placement (s116b), which puts it BESIDE the faces rather
/// than out at the row's right edge, and makes the cursor's walk the
/// order you read: the four faces, [OSC], then the slot chip. Same
/// look as the chips either side of it, because it is the same row and
/// s83's rule is to orient on what is already there.
const OSC_CHIP: []const u8 = "[OSC]";

/// Where [OSC] sits: one face-gap past the last face, the same three
/// columns of air the faces keep between themselves — per bank
/// (`DUST_OSC_DX` / `DUSK_OSC_DX`).
///
/// ... so this is what the row's LEFT side costs, which is what the
/// banner and the slot chip have to clear.
fn stripFull(osc_dx: usize) usize {
    return osc_dx + OSC_CHIP.len + 1;
}

/// The [OSC] chip itself, drawn where the strip ends.
fn drawStripOsc(c: *TextCanvas, st: *const hud.State, x: usize, osc_dx: usize, on: bool) void {
    // the toggle says its state in the colour, like every other chip on
    // this row: hot while the band is on screen
    const fg = if (on)
        theme.focus_fg
    else if (st.osc_open) theme.accent_hot else theme.text_bright;
    const bg = if (on) theme.focus_bg else theme.button_bg;
    widgets.chip(c, x + osc_dx, DUST_STRIP_Y, OSC_CHIP, fg, bg);
}

/// What the strip row's right-hand block costs. WITH the `D##`/`K##`
/// tag it is the whole sentence; without it, the two CONTROLS alone —
/// the tag is a label and the chips are cursor stops, so at the
/// 80-column floor the label is what goes (the pane's NAME field and
/// the lit rack row both still say which patch this is).
fn synthStripW(tag_len: usize, pick_len: usize, with_tag: bool) usize {
    const chip_w = pick_len + 4; // "◀ n/N ▶"
    return (if (with_tag) tag_len + 2 else 0) + 5 + chip_w;
}

/// ... and the block itself: `D01  SLOT ◀ 1/8 ▶`, right-aligned. ONE
/// function for both banks, which drew the same block twice. THREE
/// TIERS since XXX.2b: the tag goes first, then the word `SLOT` (DUST's
/// fifth face left the 80-column floor one column short of `SLOT`, and
/// the word is a label where the chip is the control), and the chip
/// itself last of all.
fn drawSynthStripRight(
    c: *TextCanvas,
    w: usize,
    strip_end: usize,
    tag: []const u8,
    pick: []const u8,
    many: bool, // more than one armed slot: the chip has something to pick
    on_chip: bool,
) void {
    const full = synthStripW(tag.len, pick.len, true);
    const with_tag = strip_end + full + 1 < w;
    const with_word = with_tag or strip_end + synthStripW(tag.len, pick.len, false) + 1 < w;
    const total = if (with_tag)
        full
    else if (with_word)
        synthStripW(tag.len, pick.len, false)
    else
        pick.len + 4;
    // dropped rather than overlapped when even that does not fit (the
    // footer tag's rule) — below the 80-column floor, where nothing on
    // this row fits anyway
    if (strip_end + total + 1 >= w) return;
    var cx = w - total - 1;
    if (with_tag) {
        c.putStr(cx, DUST_STRIP_Y, tag, theme.text_dim, theme.bg);
        cx += tag.len + 2;
    }
    // SLOT, not the synth's name (s108): the banner on the left already
    // says which synth this is, and what these arrows pick is WHICH
    // ARMED INSTANCE the pane looks through
    if (with_word) {
        c.putStr(cx, DUST_STRIP_Y, "SLOT", theme.chan_hdr, theme.bg);
        cx += 5;
    }
    const sfg = if (on_chip)
        theme.focus_fg
    else if (many) theme.accent_hot else theme.text_dim;
    const sbg = if (on_chip) theme.focus_bg else theme.bg;
    const chip_w = pick.len + 4;
    c.putRepeat(cx, DUST_STRIP_Y, chip_w, ' ', sfg, sbg);
    c.put(cx, DUST_STRIP_Y, '\u{25c0}', sfg, sbg); // putStr is byte-wise:
    c.putStr(cx + 2, DUST_STRIP_Y, pick, sfg, sbg); // codepoints go
    c.put(cx + 2 + pick.len + 1, DUST_STRIP_Y, '\u{25b6}', sfg, sbg); // through put()
}

fn dustFaceStrip(c: *TextCanvas, st: *const hud.State, x: usize) void {
    const ed = &st.dust_ed;
    const on = st.ins_focus == .editor and ed.zone == .strip;
    var dx = x;
    for (std.enums.values(dustedit.Face)) |f| {
        const here = f == ed.face;
        const fg = if (here and on)
            theme.focus_fg
        else if (here) theme.accent_hot else theme.text_dim;
        const bg = if (here and on) theme.focus_bg else theme.bg;
        const lbl = f.label();
        c.putRepeat(dx, DUST_STRIP_Y, lbl.len + 2, ' ', fg, bg);
        c.putStr(dx + 1, DUST_STRIP_Y, lbl, fg, bg);
        dx += lbl.len + 3;
    }
}

/// The whole pane for one D##.
fn drawDustDetail(c: *TextCanvas, st: *const hud.State, di: usize, w: usize) void {
    var buf: [192]u8 = undefined;
    const x = DETAIL_X;
    const p: *const dustm.Patch = if (di < st.dust_bank.len)
        &st.dust_bank[di]
    else
        &dustm.defaultPatch();
    const ed = &st.dust_ed;

    // THE SLOT SELECTOR (§6.1) wears the SUBTUNE PICKER's look (s92,
    // m64's ask): the pane's patch on its left, the armed slot the
    // editor looks through inside the chip. SHIFT+LEFT/RIGHT pick it
    // while the strip is the cursor stop; a lone armed slot still says
    // which one it is (dim, nothing to pick). There is no jam instance
    // anywhere in DUST, so the slot named here IS the one the keyboard
    // sounds. Dropped rather than overlapped when the width runs out
    // (the footer tag's rule).
    var pb: [8]u8 = undefined;
    const pick = std.fmt.bufPrint(&pb, "{d}/{d}", .{
        @as(usize, st.dust_slot) + 1, st.rig.dust.len,
    }) catch "?";
    const tag = std.fmt.bufPrint(&buf, "D{X:0>2}", .{di + 1}) catch "";
    // ... and the BANNER only when the block still has its seat after it
    const banner = synthBannerDx(x, stripFull(DUST_OSC_DX), synthStripW(tag.len, pick.len, true), w);
    if (banner > 0) drawSynthBanner(c, x, "DUST");
    dustFaceStrip(c, st, x + banner);
    drawStripOsc(c, st, x + banner, DUST_OSC_DX, st.ins_focus == .editor and ed.zone == .osc);
    // a cursor STOP of its own (s92): two RIGHTs past the last face —
    // lit exactly like the subtune picker's chip when stood on
    drawSynthStripRight(
        c,
        w,
        x + banner + stripFull(DUST_OSC_DX),
        tag,
        pick,
        st.rig.dustCount() > 1,
        st.ins_focus == .editor and ed.zone == .syn,
    );

    // XIII.f — THE ENGINE BANNER. A patch whose engine byte this build
    // does not know is LEFT ALONE (§4.2): drawing v1 readings of bytes
    // that mean something newer would be a quiet lie, so the pane says
    // the truth instead — on every face, since none of them can render
    // it. Playing already refuses (Slot.patch() is null) and editing
    // refuses with the same words (dustApply's gate).
    if (!dustm.enginePlays(p.engine)) {
        const y = DUST_STRIP_Y + 2;
        const m1 = std.fmt.bufPrint(&buf, "ENGINE v{d} - THIS DUET PLAYS v1 AND v2", .{p.engine}) catch "";
        c.putStr(x, y, m1[0..@min(m1.len, w -| x)], theme.accent_pink, theme.bg);
        const m2 = "the patch is KEPT AS-IS: not played, not edited, saved byte-verbatim";
        c.putStr(x, y + 2, m2[0..@min(m2.len, w -| x)], theme.text, theme.bg);
        const m3 = "a newer DUET reads it; delete (BKSP) is the one verb it answers";
        c.putStr(x, y + 3, m3[0..@min(m3.len, w -| x)], theme.text_dim, theme.bg);
        return;
    }

    switch (ed.face) {
        .voice => drawDustVoice(c, st, p, w),
        .tables => drawDustTables(c, st, p, w),
        .mod => drawDustMod(c, st, p, w),
        .macro => drawDustMacro(c, st, p, w),
        .fm => drawDustFm(c, st, p, w),
    }

    // ---- the hint line: what the cursor is standing on ---------------
    c.endContent(); // XVIII.h: the hint is furniture, not the pane's floor
    var hbuf: [192]u8 = undefined;
    if (st.ins_focus == .editor) {
        const text = dustedit.describe(p, ed, &hbuf);
        c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        c.putStr(x + 2, c.h - 2, text[0..@min(text.len, w -| (x + 2))], theme.text, theme.bg);
    } else {
        const tx = drawRackVerbs(c, x, c.h - 2, true);
        c.putStr(tx, c.h - 2, "SPACE = JAM: the piano plays this patch on the selected slot", theme.text_dim, theme.bg);
    }
}

/// XIV — the whole pane for one K## (drawDustDetail's shape, one bank
/// over; XIV.a ships the VOICE face and three read-only cards).
fn drawDuskDetail(c: *TextCanvas, st: *const hud.State, ki: usize, w: usize) void {
    var buf: [192]u8 = undefined;
    const x = DETAIL_X;
    const p: *const duskm.Patch = if (ki < st.dusk_bank.len)
        &st.dusk_bank[ki]
    else
        &duskm.defaultPatch();
    const ed = &st.dusk_ed;

    // THE SLOT SELECTOR — the subtune picker's chip, DUSK's own
    var pb: [8]u8 = undefined;
    const pick = std.fmt.bufPrint(&pb, "{d}/{d}", .{
        @as(usize, st.dusk_slot) + 1, st.rig.dusk.len,
    }) catch "?";
    const tag = std.fmt.bufPrint(&buf, "K{X:0>2}", .{ki + 1}) catch "";

    // the banner (when the block keeps its seat after it), then the face
    // strip (VOICE · TABLES · MOD · MACRO)
    const banner = synthBannerDx(x, stripFull(DUSK_OSC_DX), synthStripW(tag.len, pick.len, true), w);
    if (banner > 0) drawSynthBanner(c, x, "DUSK");
    {
        const on = st.ins_focus == .editor and ed.zone == .strip;
        var dx = x + banner;
        for (std.enums.values(duskedit.Face)) |f| {
            const here = f == ed.face;
            const fg = if (here and on)
                theme.focus_fg
            else if (here) theme.accent_hot else theme.text_dim;
            const bg = if (here and on) theme.focus_bg else theme.bg;
            const lbl = f.label();
            c.putRepeat(dx, DUST_STRIP_Y, lbl.len + 2, ' ', fg, bg);
            c.putStr(dx + 1, DUST_STRIP_Y, lbl, fg, bg);
            dx += lbl.len + 3;
        }
    }
    drawStripOsc(c, st, x + banner, DUSK_OSC_DX, st.ins_focus == .editor and ed.zone == .osc);
    drawSynthStripRight(
        c,
        w,
        x + banner + stripFull(DUSK_OSC_DX),
        tag,
        pick,
        st.rig.duskCount() > 1,
        st.ins_focus == .editor and ed.zone == .syn,
    );

    // THE ENGINE BANNER — LEFT ALONE, the XIII.f discipline verbatim
    if (p.engine != duskm.ENGINE_DUSK_V1) {
        const y = DUST_STRIP_Y + 2;
        const m1 = std.fmt.bufPrint(&buf, "ENGINE v{d} - THIS DUET PLAYS v1", .{p.engine}) catch "";
        c.putStr(x, y, m1[0..@min(m1.len, w -| x)], theme.accent_pink, theme.bg);
        const m2 = "the patch is KEPT AS-IS: not played, not edited, saved byte-verbatim";
        c.putStr(x, y + 2, m2[0..@min(m2.len, w -| x)], theme.text, theme.bg);
        return;
    }

    if (ed.face == .tables) {
        drawDuskTables(c, st, p, w);
    } else if (ed.face == .mod) {
        drawDuskMod(c, st, p, w);
    } else if (ed.face == .macro) {
        drawDuskMacro(c, st, p, w);
    } else {
        drawDuskVoice(c, st, p, w);
    }

    // ---- the hint line: what the cursor is standing on ---------------
    c.endContent(); // XVIII.h: the hint is furniture, not the pane's floor
    var hbuf: [192]u8 = undefined;
    if (st.ins_focus == .editor) {
        const text = duskedit.describe(p, ed, &hbuf);
        c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        c.putStr(x + 2, c.h - 2, text[0..@min(text.len, w -| (x + 2))], theme.text, theme.bg);
    } else {
        const tx = drawRackVerbs(c, x, c.h - 2, true);
        c.putStr(tx, c.h - 2, "SPACE = JAM: the piano plays this patch on the selected slot", theme.text_dim, theme.bg);
    }
}

/// The K## VOICE face: what the oscillator reads, the amp ADSR (drawn
/// contiguous, the s92 digit idiom), the LEVEL, and the pool readout.
fn drawDuskVoice(c: *TextCanvas, st: *const hud.State, p: *const duskm.Patch, w: usize) void {
    const x = DETAIL_X;
    var buf: [160]u8 = undefined;
    const ed = &st.dusk_ed;
    const dflt = duskm.Patch{};
    const focused = st.ins_focus == .editor and ed.zone == .fields;
    const y0 = DUST_STRIP_Y + 2;

    // row 0: the name
    c.putStr(x, y0, "NAME", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .name;
        const nm = p.nameTrim();
        const fg = if (on) theme.focus_fg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x + 7, y0, duskm.NAME_LEN, ' ', fg, bg);
        c.putStr(x + 7, y0, nm[0..@min(nm.len, duskm.NAME_LEN)], fg, bg);
        if (on and st.text_edit)
            widgets.valueChip(c, x + 7, y0, duskm.NAME_LEN, nm[0..@min(nm.len, duskm.NAME_LEN, ed.name_len)], true, true);
    }

    // row 1: SAMPLE · FRAME · MORPH — what the oscillator reads
    const y1 = y0 + 2;
    c.putStr(x, y1, "SAMPLE", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .sample;
        const fg = if (on) theme.focus_fg else if (p.sample == dflt.sample) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        if (p.sample == 0) {
            c.putStr(x + 7, y1, "BUILT-IN", fg, bg);
        } else {
            // the P## list's own letter (s122: it read S##, the SID pool's)
            const s = std.fmt.bufPrint(&buf, "P{X:0>2}     ", .{p.sample}) catch "P??";
            c.putStr(x + 7, y1, s, fg, bg);
        }
    }
    c.putStr(x + 17, y1, "FRAME", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .frame_len;
        const fg = if (on) theme.focus_fg else if (p.frame_len == dflt.frame_len) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d: <4}", .{p.frame_len}) catch "?";
        c.putStr(x + 23, y1, s, fg, bg);
    }
    c.putStr(x + 29, y1, "MORPH", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .morph;
        const fg = if (on) theme.focus_fg else if (p.morph == dflt.morph) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        // cast before formatting: {d} on a SIGNED int prints a '+'
        // (GOTCHAS § Zig 0.15)
        const s = std.fmt.bufPrint(&buf, "{d: >3}%", .{@as(u32, @intCast(duskedit.value(p, .morph)))}) catch "?";
        c.putStr(x + 35, y1, s, fg, bg);
    }
    // XIV.b — the alias switch: clean rides the mips, raw is the crunch
    c.putStr(x + 41, y1, "ALIAS", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .alias;
        const fg = if (on) theme.focus_fg else if (p.alias == dflt.alias) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s: []const u8 = if (p.alias == .clean) "clean" else "raw  ";
        c.putStr(x + 47, y1, s, fg, bg);
    }
    // the receipt, not a mystery (DESIGN-DUSK §10): a named S## that
    // holds nothing renders silence, and the face says so
    if (p.sample != 0) {
        const empty = blk: {
            const m = st.module orelse break :blk true;
            const si = @as(usize, p.sample) - 1;
            if (si >= m.samples.len) break :blk true;
            break :blk m.samples[si].data.len == 0;
        };
        if (empty) {
            const s = std.fmt.bufPrint(&buf, "S{X:0>2} IS EMPTY - the notes render silence", .{p.sample}) catch "";
            c.putStr(x, y1 + 1, s[0..@min(s.len, w -| x)], theme.accent_pink, theme.bg);
        }
    }

    // row 2: the amp ADSR (contiguous nibbles), the LEVEL, and XIV.d's
    // AMP SRC. THE DIMMING HONESTY (§9): while an envelope owns the
    // amp the four nibbles reach nothing (the machine runs CALC), so
    // they grey — editable, but the grey says they cannot apply.
    const y2 = y1 + 3;
    const nib_dim = duskedit.ampNibblesDim(p);
    c.putStr(x, y2, "ADSR", theme.text_dim, theme.bg);
    {
        const nibs = [4]duskedit.Field{ .atk, .dec, .sus, .rel };
        const adsr_dim = nib_dim or p.adsr == dflt.adsr;
        for (nibs, 0..) |f, i| {
            const on = focused and duskedit.slotOf(ed.cur).f == f;
            const fg = if (on) theme.focus_fg else if (adsr_dim) theme.value_off else theme.text;
            const bg = if (on) theme.focus_bg else theme.bg;
            const v: u8 = @intCast(duskedit.value(p, f));
            const ch: u8 = if (v < 10) '0' + v else 'A' + (v - 10);
            c.put(x + 7 + i, y2, ch, fg, bg);
        }
    }
    c.putStr(x + 17, y2, "LEVEL", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .amp;
        const fg = if (on) theme.focus_fg else if (p.amp == dflt.amp) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d: >2}", .{p.amp}) catch "?";
        c.putStr(x + 23, y2, s, fg, bg);
    }
    // XIV.d — who shapes the note (§9): the nibbles, or an envelope as
    // the VCA. The MOD face is where that envelope gets its shape.
    c.putStr(x + 29, y2, "AMP SRC", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .amp_src;
        const fg = if (on) theme.focus_fg else if (p.amp_src == dflt.amp_src) theme.value_off else theme.note_col;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x + 37, y2, 5, ' ', fg, bg);
        c.putStr(x + 37, y2, duskedit.ampSrcLabel(p.amp_src), fg, bg);
    }
    // XIV.f (B7) — the glide's re-gate answer: what a Gxx onto a
    // released tail does to the amp (keep resumes, zero re-articulates).
    c.putStr(x + 44, y2, "TRIG", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .amp_trig;
        const fg = if (on) theme.focus_fg else if (p.amp_trig == dflt.amp_trig) theme.value_off else theme.note_col;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x + 49, y2, 4, ' ', fg, bg);
        c.putStr(x + 49, y2, duskedit.ampTrigLabel(p.amp_trig), fg, bg);
    }

    // XIV.c — row 3: THE FILTER BASE. Cutoff and res dim while no
    // output bit (base or table) can engage the SVF — the dimming
    // honesty: the knobs stay editable, the grey says they reach
    // nothing yet.
    const yf = y2 + 2;
    const parked = !duskedit.filterCanEngage(p);
    c.putStr(x, yf, "FILTER", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .cutoff;
        const fg = if (on) theme.focus_fg else if (parked or p.filter.cutoff == dflt.filter.cutoff)
            theme.value_off
        else
            theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{X:0>3}", .{@min(p.filter.cutoff, duskm.FILTER_CUTOFF_MAX)}) catch "???";
        c.putStr(x + 7, yf, s, fg, bg);
    }
    c.putStr(x + 17, yf, "RES", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .res;
        const fg = if (on) theme.focus_fg else if (parked or p.filter.resonance == dflt.filter.resonance)
            theme.value_off
        else
            theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{X:0>2}", .{p.filter.resonance}) catch "??";
        c.putStr(x + 23, yf, s, fg, bg);
    }
    {
        const flags = [_]struct { f: duskedit.Field, lbl: []const u8, v: bool, dx: usize }{
            .{ .f = .lp, .lbl = "LP", .v = p.filter.lp, .dx = 29 },
            .{ .f = .bp, .lbl = "BP", .v = p.filter.bp, .dx = 35 },
            .{ .f = .hp, .lbl = "HP", .v = p.filter.hp, .dx = 41 },
        };
        for (flags) |fl| {
            c.putStr(x + fl.dx, yf, fl.lbl, theme.text_dim, theme.bg);
            const on = focused and duskedit.slotOf(ed.cur).f == fl.f;
            const fg = if (on) theme.focus_fg else if (fl.v) theme.note_col else theme.value_off;
            const bg = if (on) theme.focus_bg else theme.bg;
            c.putStr(x + fl.dx + 3, yf, if (fl.v) "on" else "--", fg, bg);
        }
    }
    // B14 — the DRIVE, beside the outputs it feeds (a quantity: decimal)
    c.putStr(x + 47, yf, "DRV", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .drive;
        const fg = if (on) theme.focus_fg else if (parked or p.filter.drive == dflt.filter.drive)
            theme.value_off
        else
            theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d: <3}", .{p.filter.drive}) catch "?";
        c.putStr(x + 51, yf, s, fg, bg);
    }

    // XIV.e — THE VOICE GRID (§8's second half): the count row, then
    // eight interval and eight detune cells. THE DIMMING HONESTY: at
    // one voice the strum/width/phase gate nothing; a cell past the
    // VOICES count waits for the count to grow over it.
    const yv = yf + 2;
    const pdim = duskedit.polyDim(p);
    c.putStr(x, yv, "VOICES", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .voices;
        const fg = if (on) theme.focus_fg else if (p.voices == dflt.voices) theme.value_off else theme.note_col;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d}", .{p.voices}) catch "?";
        c.putStr(x + 7, yv, s, fg, bg);
    }
    c.putStr(x + 17, yv, "STRUM", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .strum;
        const fg = if (on) theme.focus_fg else if (pdim or p.strum_ms == dflt.strum_ms) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d}ms  ", .{p.strum_ms}) catch "?";
        c.putStr(x + 23, yv, s[0..@min(s.len, 6)], fg, bg);
    }
    c.putStr(x + 29, yv, "WIDTH", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .width;
        const fg = if (on) theme.focus_fg else if (pdim or p.width == dflt.width) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const s = std.fmt.bufPrint(&buf, "{d: <2}", .{p.width}) catch "?";
        c.putStr(x + 35, yv, s, fg, bg);
    }
    c.putStr(x + 41, yv, "PHASE", theme.text_dim, theme.bg);
    {
        const on = focused and duskedit.slotOf(ed.cur).f == .phase;
        const fg = if (on) theme.focus_fg else if (pdim or p.phase == dflt.phase) theme.value_off else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putStr(x + 47, yv, duskedit.phaseLabel(p.phase), fg, bg);
    }
    // the two grid rows: voice 1 leftmost .. voice 8 rightmost (the
    // strum's own rake order; WIDTH spreads them the same way)
    const ints = [8]duskedit.Field{ .int1, .int2, .int3, .int4, .int5, .int6, .int7, .int8 };
    const dets = [8]duskedit.Field{ .det1, .det2, .det3, .det4, .det5, .det6, .det7, .det8 };
    c.putStr(x, yv + 1, "INT", theme.text_dim, theme.bg);
    c.putStr(x, yv + 2, "DET", theme.text_dim, theme.bg);
    for (0..duskm.MAX_VOICES) |vi| {
        const dx = x + 7 + vi * 5;
        inline for (.{ ints, dets }, .{ @as(usize, 0), 1 }) |fields, row| {
            const f = fields[vi];
            const v: i32 = duskedit.value(p, f);
            const dv: i32 = duskedit.value(&dflt, f);
            const on = focused and duskedit.slotOf(ed.cur).f == f;
            const fg = if (on) theme.focus_fg else if (duskedit.voiceCellDim(p, f) or v == dv)
                theme.value_off
            else
                theme.text;
            const bg = if (on) theme.focus_bg else theme.bg;
            const s = std.fmt.bufPrint(&buf, "{s}{d}", .{
                @as([]const u8, if (v > 0) "+" else ""), v,
            }) catch "?";
            // RIGHT-ALIGNED in the cell (s108, m64's ask): sixteen signed
            // numbers of one, two and three digits left a ragged right
            // edge down the grid; ending them all on the same column is
            // what makes the two rows read as a table of eight voices.
            const t = s[0..@min(s.len, 4)];
            c.putRepeat(dx, yv + 1 + row, 4, ' ', fg, bg);
            c.putStr(dx + 4 - t.len, yv + 1 + row, t, fg, bg);
        }
    }

    // the pool readout: instances sounding on the selected slot NOW
    const y3 = yv + 4;
    const s = std.fmt.bufPrint(&buf, "pool: {d} notes, {d} of {d} voices" ++ widgets.DOT ++
        "a new note releases the last" ++ widgets.DOT ++
        "when full, the oldest is stolen whole", .{
        st.dusk_live, st.dusk_voices, duskm.POOL,
    }) catch "";
    widgets.putJoined(c, x, y3, s[0..@min(s.len, w -| x)], theme.text_dim);
    // XXXI THE BOTTOM ROW, one blank line under the pool readout
    drawRareRow(c, y3 + 2, if (st.ins_focus == .editor and ed.zone == .rare) 0 else null);
}

// ---------------------------------------------------- the DUSK TABLES face
//
// XIV.b — XIII.b's face one bank over; XIV.c made the third column
// REAL: MORPH, PITCH and FILTER, each scanned per note instance. The
// playhead is the NEWEST live note's own scan (the Resolution-panel
// law): DUSK's scanners run per note instance, so the lit row is that
// note's.

fn duskTabW(w: usize) usize {
    const pane = w -| DETAIL_X;
    return if (pane >= DTAB_W_WIDE * duskm.TABLES) DTAB_W_WIDE else DTAB_W_NARROW;
}

/// How many step rows the DUSK tables can show at this height.
pub fn duskRowsVisible(h: usize) usize {
    const top = DTAB_TOP + duskedit.HEAD_ROWS + 1;
    return if (h > top + 3) h - top - 3 else 1;
}

/// Keep the cursor's step on screen — per table, each its own viewport.
/// The MOD half reads the live layers too (its pinned panel's height
/// depends on how many lines have something to say — the dust rule).
pub fn duskScrollFollow(ed: *duskedit.Editor, p: *const duskm.Patch, st: *const hud.State, h: usize) void {
    duskedit.clamp(ed, p);
    if (ed.face == .mod) return duskModScrollFollow(ed, p, st, h);
    if (ed.face == .macro) return duskMacScrollFollow(ed, h);
    if (ed.face != .tables or ed.zone != .fields) return;
    const vis = duskRowsVisible(h);
    const i = @intFromEnum(ed.tab);
    if (ed.row < ed.scroll[i]) ed.scroll[i] = ed.row;
    if (ed.row >= ed.scroll[i] + vis) ed.scroll[i] = @intCast(ed.row + 1 - vis);
}

/// XIV.f — the MACRO stack's viewport (dust's follow one bank over).
pub fn duskMacScrollFollow(ed: *duskedit.Editor, h: usize) void {
    if (ed.zone != .fields) return;
    const vis = macVisible(h);
    if (vis == 0) return;
    const at: usize = @as(usize, ed.mac_row) + 1; // the header is line 0
    var s: usize = ed.mac_scroll;
    if (at < s) s = at;
    if (at >= s + vis) s = at + 1 - vis;
    if (s == 1) s = 0; // take the header when it is one line away
    if (s + vis > KMAC_LINES) s = KMAC_LINES -| vis;
    ed.mac_scroll = @intCast(@min(s, 255));
}

// ------------------------------------------------ THE DUSK MOD FACE (XIV.d)
//
// XIII.c's stacked page one bank over: LFO A-D · ENV A-D · ROUTE 1-8
// scrolling over the pinned RESOLUTION panel. Sixteen cursor rows
// (four envelopes here — ruling 6); the panel is VOICE-LESS (one
// oscillator per note until XIV.e) and shows the NEWEST instance.

const KMOD_HDR_LFO: usize = 0;
const KMOD_HDR_ENV: usize = duskm.LFOS + 2;
const KMOD_HDR_RTE: usize = duskm.LFOS + duskm.MOD_ENVS + 4;
const KMOD_LINES: usize = duskm.LFOS + duskm.MOD_ENVS + duskm.MOD_ROUTES + 5;

fn kmodLineOf(row: u8) usize {
    const cell = duskedit.modAt(row, 0);
    return switch (cell.zone) {
        .lfo => KMOD_HDR_LFO + 1 + cell.idx,
        .env => KMOD_HDR_ENV + 1 + cell.idx,
        .route => KMOD_HDR_RTE + 1 + cell.idx,
    };
}

fn kmodHeaderOf(row: u8) usize {
    return switch (duskedit.modAt(row, 0).zone) {
        .lfo => KMOD_HDR_LFO,
        .env => KMOD_HDR_ENV,
        .route => KMOD_HDR_RTE,
    };
}

/// How many RESOLUTION rows are worth drawing (the dust cap).
const KMOD_RES_MAX: usize = 5;

const KModResLine = struct {
    row: duskm.ResRow,
    view: duskm.ResView,
    /// bit per ROUTE reaching this row — while nothing is sounding the
    /// numbers are dashes, so the contributors are the row's own tell
    routes: u8,
};

fn kresRoutes(p: *const duskm.Patch, rr: duskm.ResRow) u8 {
    var m: u8 = 0;
    for (p.routes, 0..) |rt, i| {
        if (rt.live() and rr.wants(rt.dst)) m |= @as(u8, 1) << @intCast(i);
    }
    return m;
}

/// A row's BASE, straight off the patch (§4.3 rule 1) — the panel is
/// right before a note has ever played.
fn kresBase(p: *const duskm.Patch, rr: duskm.ResRow) i16 {
    return switch (rr) {
        .cutoff => @intCast(@min(p.filter.cutoff, duskm.FILTER_CUTOFF_MAX)),
        .res => p.filter.resonance,
        .drive => p.filter.drive,
        .morph => @intCast(@as(i32, @intFromFloat(@round(std.math.clamp(p.morph, 0.0, 1.0) * 100.0)))),
        .pitch => 0, // the played note itself
        .amp => p.amp,
    };
}

fn kresViewOf(p: *const duskm.Patch, st: *const hud.State, rr: duskm.ResRow) duskm.ResView {
    var v = st.dusk_res[@intFromEnum(rr)];
    v.base = kresBase(p, rr);
    if (!st.dusk_res_live) {
        v.held = 0;
        v.mod = 0;
        v.final = 0;
    }
    return v;
}

/// The panel's rows: only parameters a table or a route is actually
/// contributing to (§6.2's rule, one bank over). Voice-less, so the
/// dust collapse machinery dissolves into a plain filter.
fn kmodResLines(
    p: *const duskm.Patch,
    st: *const hud.State,
    out: *[KMOD_RES_MAX]KModResLine,
) usize {
    var n: usize = 0;
    for (std.enums.values(duskm.ResRow)) |rr| {
        var live = false;
        if (rr.table()) |tb| live = p.clockAt(tb).on();
        if (!live) live = kresRoutes(p, rr) != 0;
        if (!live) continue;
        if (n < KMOD_RES_MAX)
            out[n] = .{ .row = rr, .view = kresViewOf(p, st, rr), .routes = kresRoutes(p, rr) };
        n += 1;
    }
    return n;
}

/// The scrolling half's height, and where the pinned panel starts.
fn kmodPanelTop(p: *const duskm.Patch, st: *const hud.State, h: usize) usize {
    var rows: [KMOD_RES_MAX]KModResLine = undefined;
    const n = @min(kmodResLines(p, st, &rows), KMOD_RES_MAX);
    const panel = n + 1; // its own header, always
    const bottom = h -| 3;
    const pinned = bottom -| (panel -| 1);
    // PINNED means never scrolled off, not "always at the floor"
    return @min(pinned, DTAB_TOP + KMOD_LINES + 1);
}

pub fn duskModScrollFollow(
    ed: *duskedit.Editor,
    p: *const duskm.Patch,
    st: *const hud.State,
    h: usize,
) void {
    if (ed.zone != .fields) return;
    const top = kmodPanelTop(p, st, h);
    const vis = (top -| 1) -| DTAB_TOP;
    if (vis == 0) return;
    const at = kmodLineOf(ed.mod_row);
    var s: usize = ed.mod_scroll;
    if (at < s) s = at;
    if (at >= s + vis) s = at + 1 - vis;
    // take the block's own header when it sits one line over the edge
    const hdr = kmodHeaderOf(ed.mod_row);
    if (s == hdr + 1) s = hdr;
    if (s + vis > KMOD_LINES) s = KMOD_LINES -| vis;
    ed.mod_scroll = @intCast(@min(s, 255));
}

/// One MOD cell — the dust cell's colours, DUSK's cursor state.
fn kmodCell(
    c: *TextCanvas,
    st: *const hud.State,
    row: u8,
    col: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    hi: bool,
) void {
    const ed = &st.dusk_ed;
    const on = st.ins_focus == .editor and ed.face == .mod and ed.zone == .fields and
        ed.mod_row == row and ed.mod_col == col;
    const fg = if (on) theme.bg else if (hi) theme.text else theme.value_off;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    // an EMPTY cell is one middle dot, as a CODEPOINT (`putStr` is
    // byte-wise — the s83/s85 gotcha, twice bitten)
    if (text.len == 0) {
        c.put(dx, y, 0x00B7, if (on) fg else theme.dots, bg);
        return;
    }
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

fn drawDuskMod(c: *TextCanvas, st: *const hud.State, p: *const duskm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dusk_ed;
    const top = kmodPanelTop(p, st, c.h);
    const vis = (top -| 1) -| DTAB_TOP;
    const scroll: usize = ed.mod_scroll;

    var ln: usize = scroll;
    while (ln < scroll + vis and ln < KMOD_LINES) : (ln += 1) {
        const y = DTAB_TOP + (ln - scroll);
        if (ln == KMOD_HDR_LFO) {
            c.putStr(x, y, "LFO", theme.table_hdr, theme.bg);
            const hdr = [duskedit.LFO_COLS][]const u8{ "SHAPE", "RATE", "UNI", "DPTH", "RTRG", "QNT", "PH", "FADE" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_LFO_X[i], y, t, theme.table_hdr, theme.bg);
            continue;
        }
        if (ln == KMOD_HDR_ENV) {
            c.putStr(x, y, "ENV", theme.table_hdr, theme.bg);
            const hdr = [duskedit.ENV_COLS][]const u8{ "DLY", "ATK", "HLD", "DEC", "SUS%", "REL", "CRV", "LOOP" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_ENV_X[i], y, t, theme.table_hdr, theme.bg);
            continue;
        }
        if (ln == KMOD_HDR_RTE) {
            c.putStr(x, y, "RTE", theme.table_hdr, theme.bg);
            const hdr = [duskedit.ROUTE_COLS][]const u8{ "SOURCE", "DESTINATION", "AMOUNT", "CRV" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_RTE_X[i], y, t, theme.table_hdr, theme.bg);
            if (x + 38 + 6 < w) c.putStr(x + 38, y, "TARGET", theme.table_hdr, theme.bg);
            continue;
        }
        if (ln < KMOD_HDR_ENV) {
            const idx = ln - KMOD_HDR_LFO - 1;
            if (idx < duskm.LFOS) drawKModLfo(c, st, p, @intCast(idx), y, &buf);
        } else if (ln < KMOD_HDR_RTE) {
            const idx = ln - KMOD_HDR_ENV - 1;
            if (idx < duskm.MOD_ENVS) drawKModEnv(c, st, p, @intCast(idx), y, &buf);
        } else {
            drawKModRoute(c, st, p, @intCast(ln - KMOD_HDR_RTE - 1), y, w, &buf);
        }
    }
    if (scroll > 0) c.putStr(x + 50, DTAB_TOP, "^", theme.text_dim, theme.bg);
    if (scroll + vis < KMOD_LINES)
        c.putStr(x + 50, DTAB_TOP + vis - 1, "v", theme.text_dim, theme.bg);

    drawDuskRes(c, st, p, top, w, &buf);
}

fn drawKModLfo(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    idx: u8,
    y: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const l = &p.lfos[idx];
    const on = l.on();
    const row = duskedit.modRowOf(.lfo, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {c}", .{@as(u8, 'A') + idx}) catch " ?";
    c.putStr(x, y, name, if (on) theme.accent_hot else theme.text_dim, theme.bg);
    const texts = [duskedit.LFO_COLS][]const u8{
        shortShape(l.shape),
        std.fmt.bufPrint(buf[4..16], "{d:.2}", .{l.rate}) catch "?",
        switch (l.rate_mode) {
            .hz => "Hz",
            .per_tick => "/tk",
            .per_row => "/rw",
        },
        std.fmt.bufPrint(buf[16..24], "{s}{d}", .{
            @as([]const u8, if (l.depth > 0) "+" else ""),
            l.depth,
        }) catch "?",
        switch (l.retrig) {
            .free => "free",
            // the shared run restarts at every note-on (the slot-scope
            // limitation, §8); DUSK has no grain, so `grn` never draws
            .on_note, .on_grain => "note",
        },
        std.fmt.bufPrint(buf[24..32], "{d}", .{l.quantize}) catch "?",
        std.fmt.bufPrint(buf[32..40], "{X:0>2}", .{l.phase}) catch "??",
        std.fmt.bufPrint(buf[40..52], "{d}", .{l.fade_ms}) catch "?",
    };
    for (texts, 0..) |t, i|
        kmodCell(c, st, row, @intCast(i), x + MOD_LFO_X[i], y, MOD_LFO_W[i], t, on);
}

fn drawKModEnv(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    idx: u8,
    y: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const e = &p.mod_envs[idx];
    const shaped = !std.meta.eql(e.*, duskm.ModEnv{});
    const row = duskedit.modRowOf(.env, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {c}", .{@as(u8, 'A') + idx}) catch " ?";
    // the envelope that OWNS the amp wears the note colour: the VOICE
    // face's AMP SRC points here, and the tie should read both ways
    const owns = p.amp_src.envIndex() == @as(?usize, idx);
    c.putStr(x, y, name, if (owns) theme.note_col else if (shaped) theme.accent_hot else theme.text_dim, theme.bg);
    const texts = [duskedit.ENV_COLS][]const u8{
        std.fmt.bufPrint(buf[4..12], "{d}", .{e.delay_ms}) catch "?",
        std.fmt.bufPrint(buf[12..20], "{d}", .{e.attack_ms}) catch "?",
        std.fmt.bufPrint(buf[20..28], "{d}", .{e.hold_ms}) catch "?",
        std.fmt.bufPrint(buf[28..36], "{d}", .{e.decay_ms}) catch "?",
        std.fmt.bufPrint(buf[36..44], "{d}", .{e.sustain}) catch "?",
        std.fmt.bufPrint(buf[44..52], "{d}", .{e.release_ms}) catch "?",
        shortCurve(e.curve),
        if (e.loop) "on" else "--",
    };
    for (texts, 0..) |t, i|
        kmodCell(c, st, row, @intCast(i), x + MOD_ENV_X[i], y, MOD_ENV_W[i], t, shaped or owns);
}

fn drawKModRoute(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    idx: u8,
    y: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const rt = &p.routes[idx];
    const live = rt.live();
    const row = duskedit.modRowOf(.route, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {d}", .{idx + 1}) catch " ?";
    c.putStr(x, y, name, if (live) theme.accent_hot else theme.rownum, theme.bg);
    const texts = [duskedit.ROUTE_COLS][]const u8{
        rt.src.label(),
        if (rt.dst == .none) "" else rt.dst.label(),
        if (rt.dst == .none) "" else std.fmt.bufPrint(buf[4..16], "{s}{d}", .{
            @as([]const u8, if (rt.amount > 0) "+" else ""),
            rt.amount,
        }) catch "?",
        shortRouteCurve(rt.curve),
    };
    for (texts, 0..) |t, i|
        kmodCell(c, st, row, @intCast(i), x + MOD_RTE_X[i], y, MOD_RTE_W[i], t, live);
    // THE TARGET COLUMN, derived and never editable (the dust rule)
    if (x + 38 + 11 < w) {
        const tgt = rt.dst.target();
        const tfg = if (live) theme.text_dim else theme.value_off;
        c.putRepeat(x + 38, y, @min(w -| (x + 38), 12), ' ', tfg, theme.bg);
        c.putStr(x + 38, y, tgt, tfg, theme.bg);
    }
}

/// THE RESOLUTION PANEL, DUSK's own — §4.3 made visible for the NEWEST
/// note instance, voice-less, pinned at the bottom.
fn drawDuskRes(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    top: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    var rows: [KMOD_RES_MAX]KModResLine = undefined;
    const total = kmodResLines(p, st, &rows);
    const n = @min(total, KMOD_RES_MAX);
    const live = st.dusk_res_live;
    c.putStr(x, top, "RESOLUTION", theme.table_hdr, theme.bg);
    for ([_][]const u8{ "BASE", "HELD", "MOD", "FINAL" }, 0..) |t, i| {
        const cx = x + 12 + i * 6;
        if (cx + t.len < w) c.putStr(cx, top, t, theme.table_hdr, theme.bg);
    }
    if (x + 37 + 4 < w) {
        var hb: [40]u8 = undefined;
        const tail: []const u8 = if (total > n)
            std.fmt.bufPrint(&hb, "FROM  +{d} more", .{total - n}) catch "FROM"
        else if (!live)
            "(nothing sounding)"
        else
            "FROM";
        c.putStr(x + 37, top, tail, theme.text_dim, theme.bg);
    }
    if (n == 0) {
        c.putStr(x + 12, top, "- no table and no route is moving anything yet", theme.text_dim, theme.bg);
        return;
    }
    for (rows[0..n], 0..) |ln, i| {
        const y = top + 1 + i;
        if (y >= c.h -| 2) break;
        const rr = ln.row;
        const v = ln.view;
        c.putStr(x + 1, y, rr.label(), theme.text, theme.bg);
        // A REGISTER READS HEX, a quantity decimal (the house rule):
        // cutoff and res are the register dialect; drive, morph %,
        // pitch cents and level are quantities.
        const hex = rr == .cutoff or rr == .res;
        const cells = [4]i32{ v.base, v.held, v.mod, v.final };
        for (cells, 0..) |raw, k| {
            const cx = x + 12 + k * 6;
            if (cx + 5 >= w) break;
            const text: []const u8 = if (!live)
                (if (k == 0) fmtRes(buf, raw, hex, false) else "-")
            else if (k == 2)
                fmtRes(buf, raw, hex, true) // the MOD column is signed
            else
                fmtRes(buf, raw, hex, false);
            const col = if (k == 3) theme.accent_hot else if (k == 2 and raw != 0)
                theme.note_col
            else
                theme.text;
            c.putRepeat(cx, y, 5, ' ', col, theme.bg);
            c.putStr(cx, y, text[0..@min(text.len, 5)], col, theme.bg);
        }
        if (x + 37 < w) {
            var fb: [64]u8 = undefined;
            const from = kresFrom(p, rr, ln.routes, v.from, &fb);
            c.putRepeat(x + 37, y, w -| (x + 37), ' ', theme.text_dim, theme.bg);
            c.putStr(x + 37, y, from[0..@min(from.len, w -| (x + 37))], theme.text_dim, theme.bg);
        }
    }
}

/// The `from` column: the table step that wrote the held value, then
/// every route adding to it — "filter 03 + env_a" is the sentence the
/// panel exists to write.
fn kresFrom(
    p: *const duskm.Patch,
    rr: duskm.ResRow,
    routes: u8,
    from: u16,
    buf: []u8,
) []const u8 {
    var n: usize = 0;
    if (from > 0) {
        if (rr.table()) |tb| {
            const nm: []const u8 = switch (tb) {
                .morph => "morph",
                .pitch => "pitch",
                .filter => "filter",
            };
            const s = std.fmt.bufPrint(buf[n..], "{s} {X:0>2}", .{ nm, from - 1 }) catch "";
            n += s.len;
        }
    }
    for (p.routes, 0..) |rt, i| {
        if (routes & (@as(u8, 1) << @intCast(i)) == 0) continue;
        const s = std.fmt.bufPrint(buf[n..], "{s}{s}", .{
            @as([]const u8, if (n > 0) " + " else ""),
            rt.src.label(),
        }) catch break;
        n += s.len;
    }
    if (n == 0) return "the patch";
    return buf[0..n];
}

// ---------------------------------------------- THE DUSK MACRO FACE (XIV.f)
//
// dust's page one bank over: seventeen rows of one grid (VEL, then
// M01..M10 hex), the five binding columns, the NOW column read off the
// audio thread, and the two teaching lines. Same geometry — the two
// faces should read as one page in two banks.

/// header + the seventeen rows
const KMAC_LINES: usize = 1 + duskedit.MACRO_ROWS;

fn drawDuskMacro(c: *TextCanvas, st: *const hud.State, p: *const duskm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dusk_ed;
    const vis = macVisible(c.h);
    const scroll: usize = ed.mac_scroll;

    var ln: usize = scroll;
    while (ln < scroll + vis and ln < KMAC_LINES) : (ln += 1) {
        const y = DTAB_TOP + (ln - scroll);
        if (ln == 0) {
            const hdr = [duskedit.MACRO_COLS][]const u8{ "LABEL", "DESTINATION", "MIN", "MAX", "CRV" };
            for (hdr, 0..) |t, i| c.putStr(x + MAC_X[i], y, t, theme.table_hdr, theme.bg);
            if (x + MAC_NOW_X + 4 < w)
                c.putStr(x + MAC_NOW_X, y, "NOW", theme.table_hdr, theme.bg);
            continue;
        }
        drawDuskMacRow(c, st, p, @intCast(ln - 1), y, w, &buf);
    }
    if (scroll > 0) c.putStr(x + 46, DTAB_TOP, "^", theme.text_dim, theme.bg);
    if (scroll + vis < KMAC_LINES)
        c.putStr(x + 46, DTAB_TOP + vis - 1, "v", theme.text_dim, theme.bg);

    // ---- the two lines that teach the pair ---------------------------
    const ty = c.h -| 4;
    const sel = std.fmt.bufPrint(&buf, "SF{X:0>1} picks the slot   Z00-Z7F sends into it   the selected slot is M{X:0>2}", .{
        @as(usize, st.dusk_macro_sel) & 0xF,
        @as(usize, st.dusk_macro_sel) + 1,
    }) catch "";
    c.putStr(x, ty, sel[0..@min(sel.len, w -| x)], theme.text_dim, theme.bg);
    const vel = "the vol column is VELOCITY 0-64 (empty = 64) and lands on the VEL row";
    c.putStr(x, ty + 1, vel[0..@min(vel.len, w -| x)], theme.text_dim, theme.bg);
}

fn drawDuskMacRow(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    row: u8,
    y: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const b = duskedit.bindAt(p, row);
    const live = b.live();
    // the row's own identity, which is not the label: the label is a
    // name you choose, `VEL`/`M01` is where the pattern addresses it
    const tag = if (row == 0)
        "VEL"
    else
        std.fmt.bufPrint(buf[0..4], "M{X:0>2}", .{@as(usize, row)}) catch "M??";
    c.putStr(x, y, tag, if (live) theme.accent_hot else theme.rownum, theme.bg);
    const texts = [duskedit.MACRO_COLS][]const u8{
        if (b.labelTrim().len > 0)
            b.labelTrim()
        else if (row == 0) "velocity" else "",
        if (b.dest == .none) "" else b.dest.label(),
        if (b.dest == .none) "" else std.fmt.bufPrint(buf[8..20], "{s}{d}", .{
            @as([]const u8, if (b.min > 0) "+" else ""),
            b.min,
        }) catch "?",
        if (b.dest == .none) "" else std.fmt.bufPrint(buf[20..32], "{s}{d}", .{
            @as([]const u8, if (b.max > 0) "+" else ""),
            b.max,
        }) catch "?",
        shortBindCurve(b.curve),
    };
    for (texts, 0..) |t, i|
        kmacCell(c, st, row, @intCast(i), x + MAC_X[i], y, MAC_W[i], t, live);

    // THE NOW COLUMN is what the COLUMN is holding this instant, read
    // off the audio thread — the newest note's velocity and the last
    // `Zxx` each macro was sent. A macro nobody has sent anything to
    // shows nothing at all, because that is the difference that decides
    // whether its range applies (§5.4).
    if (x + MAC_NOW_X + 4 >= w) return;
    const now: []const u8 = if (row == 0)
        std.fmt.bufPrint(buf[32..44], "{d}", .{st.dusk_vel}) catch ""
    else if (st.dusk_macro[@min(row - 1, duskm.MACROS - 1)]) |v|
        std.fmt.bufPrint(buf[32..44], "z{X:0>2}", .{v}) catch ""
    else
        "";
    c.putRepeat(x + MAC_NOW_X, y, @min(w -| (x + MAC_NOW_X), 5), ' ', theme.text_dim, theme.bg);
    c.putStr(x + MAC_NOW_X, y, now, theme.accent_hot, theme.bg);
}

fn kmacCell(
    c: *TextCanvas,
    st: *const hud.State,
    row: u8,
    col: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    hi: bool,
) void {
    const ed = &st.dusk_ed;
    const on = st.ins_focus == .editor and ed.face == .macro and ed.zone == .fields and
        ed.mac_row == row and ed.mac_col == col;
    // s166: an OPEN label (column 0) wears the project page's chip
    if (on and col == 0 and st.text_edit)
        return widgets.valueChip(c, dx, y, wid, text[0..@min(text.len, wid, ed.label_len)], true, true);
    // an unbound macro's cells are grey, not the label's blue (s92)
    const fg = if (on) theme.bg else if (hi) theme.text else theme.value_off;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    if (text.len == 0) {
        c.put(dx, y, 0x00B7, if (on) fg else theme.dots, bg);
        return;
    }
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

fn drawDuskTables(c: *TextCanvas, st: *const hud.State, p: *const duskm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dusk_ed;
    const vis = duskRowsVisible(c.h);
    const names = [_][]const u8{ "MORPH", "PITCH", "FILTER" };
    const stride = duskTabW(w);

    for (0..duskm.TABLES) |ti| {
        const tb: duskm.Table = @enumFromInt(ti);
        const tx = x + ti * stride;
        if (tx + 4 >= w) break;
        const clock = p.clockAt(tb);
        const here = ed.tab == tb;
        c.putStr(tx, DTAB_TOP - 1, names[ti], if (here) theme.accent_hot else theme.table_hdr, theme.bg);

        // ---- the 2x3 header grid ------------------------------------
        drawDuskHead(c, st, clock, tb, tx, &buf);

        // ---- the steps ----------------------------------------------
        const top = DTAB_TOP + duskedit.HEAD_ROWS;
        const scroll: usize = ed.scroll[ti];
        const last = duskedit.appendRow(p, tb);
        var i: usize = 0;
        while (i < vis) : (i += 1) {
            const row = scroll + i;
            if (row > last) break;
            const y = top + i;
            const idx = std.fmt.bufPrint(&buf, "{X:0>2}", .{row}) catch "??";
            // THE PLAYHEAD: where the NEWEST live note's scan stands.
            const playing = if (ti < st.dusk_scan.len) st.dusk_scan[ti] else null;
            const lit = playing != null and playing.? == row;
            c.putStr(tx, y, idx, if (lit) theme.accent_hot else theme.rownum, theme.bg);
            drawDuskStep(c, st, p, tb, @intCast(row), tx + 3, y, &buf);
        }
        if (scroll > 0) c.put(tx + stride - 2, top, '^', theme.text_dim, theme.bg);
        if (last >= scroll + vis) {
            const more = std.fmt.bufPrint(&buf, "+{d}", .{last + 1 - scroll - vis}) catch "+?";
            c.putStr(tx, top + vis - 1, more, theme.text_dim, theme.bg);
        }
    }

    // the footer: what the scanners cost is arithmetic, so the row
    // reports the SPEED each clock resolves to — a number must say
    // what it is relative to, and Hz is the shared floor
    const by = c.h - 3;
    const clk = duskm.Clock{}; // the nominal 125/6 — the engine follows the song's
    const foot = std.fmt.bufPrint(&buf, "morph {d:.1}/s  pitch {d:.1}/s  filt {d:.1}/s  per NOTE - each note scans from the top  DUSK{d}", .{
        p.clockAt(.morph).stepsPerSec(clk),
        p.clockAt(.pitch).stepsPerSec(clk),
        p.clockAt(.filter).stepsPerSec(clk),
        @as(usize, st.dusk_slot) + 1,
    }) catch "";
    c.putStr(x, by, foot[0..@min(foot.len, w -| x)], theme.text_dim, theme.bg);
}

fn duskHeadCell(
    c: *TextCanvas,
    st: *const hud.State,
    tb: duskm.Table,
    hrow: u8,
    hcol: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    dim: bool,
) void {
    const ed = &st.dusk_ed;
    const on = st.ins_focus == .editor and ed.face == .tables and
        ed.zone == .head and ed.tab == tb and ed.head_row == hrow and ed.head_col == hcol;
    // a clock nothing runs (len 0) shows grey values, not the label's
    // blue (the mixer's s67 rule, the DUST tables' own)
    const fg = if (on) theme.bg else if (dim) theme.value_off else theme.text;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

fn drawDuskHead(
    c: *TextCanvas,
    st: *const hud.State,
    clock: *const duskm.TableClock,
    tb: duskm.Table,
    tx: usize,
    buf: []u8,
) void {
    const off = clock.len == 0;
    // line 0: the RATE and its UNIT, then the direction
    const rate = std.fmt.bufPrint(buf[0..24], "{d:.0}", .{clock.rate}) catch "?";
    duskHeadCell(c, st, tb, 0, 0, tx, DTAB_TOP, 4, rate, off);
    const unit: []const u8 = switch (clock.rate_mode) {
        .hz => "Hz",
        .per_tick => "/tk",
        .per_row => "/rw",
    };
    duskHeadCell(c, st, tb, 0, 1, tx + HEAD_C1, DTAB_TOP, 3, unit, off);
    const dir: []const u8 = switch (clock.dir) {
        .fwd => "fwd",
        .rev => "rev",
        .pingpong => "png",
        .random => "rnd",
    };
    duskHeadCell(c, st, tb, 0, 2, tx + HEAD_C2, DTAB_TOP, 3, dir, off);

    // line 1: LEN and the loop it walks — on DUST's own grid (s108),
    // the loop's numbers under the UNIT and flush with `fwd`'s end
    const len = std.fmt.bufPrint(buf[24..40], "L{X:0>2}", .{clock.len}) catch "L??";
    duskHeadCell(c, st, tb, 1, 0, tx, DTAB_TOP + 1, 3, len, off);
    const la = std.fmt.bufPrint(buf[40..48], "{X:0>2}", .{clock.loopA()}) catch "??";
    duskHeadCell(c, st, tb, 1, 1, tx + HEAD_C1, DTAB_TOP + 1, 2, la, off);
    c.putStr(tx + HEAD_C1 + 3, DTAB_TOP + 1, "-", theme.text_dim, theme.bg);
    const lb = std.fmt.bufPrint(buf[48..56], "{X:0>2}", .{clock.loopB()}) catch "??";
    duskHeadCell(c, st, tb, 1, 2, tx + HEAD_W - 2, DTAB_TOP + 1, 2, lb, off);
}

/// One step cell, in its table's own dialect. Past `len` it is the
/// APPEND row — dots that grow a step when typed into (s80's rule).
fn drawDuskStep(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const duskm.Patch,
    tb: duskm.Table,
    row: u8,
    dx: usize,
    y: usize,
    buf: []u8,
) void {
    const ed = &st.dusk_ed;
    const focused = st.ins_focus == .editor and ed.face == .tables and
        ed.zone == .fields and ed.tab == tb and ed.row == row;
    const append = row >= p.clockAt(tb).len;
    const cols = duskedit.stepCols(tb);
    // each table's cell layout inside its column, as (offset, width) —
    // the filter's three cells are DUST's own (cutoff, res, mode)
    const lay: [3][2]usize = switch (tb) {
        .morph => .{ .{ 0, 1 }, .{ 1, 4 }, .{ 0, 0 } },
        .pitch => .{ .{ 0, 1 }, .{ 1, 5 }, .{ 0, 0 } },
        .filter => .{ .{ 0, 3 }, .{ 4, 2 }, .{ 7, 1 } },
    };
    var col: u8 = 0;
    while (col < cols) : (col += 1) {
        const on = focused and ed.col == col;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const wid = lay[col][1];
        const cx = dx + lay[col][0];
        if (append or duskStepEmpty(p, tb, row, col)) {
            // `··` — this step says nothing, and the held value stays
            // where the table last put it (the hold rule, on screen)
            c.putRepeat(cx, y, wid, if (on) ' ' else '\u{00B7}', if (on) fg else theme.dots, bg);
            continue;
        }
        const text = duskStepText(p, tb, row, col, buf);
        c.putRepeat(cx, y, wid, ' ', fg, bg);
        c.putStr(cx, y, text[0..@min(text.len, wid)], if (on)
            fg
        else
            duskStepColor(tb, col), bg);
    }
}

/// Does this cell say NOTHING? (A morph hold's value cell, or a filter
/// field whose `set_` flag is off — the hold rule, on screen.)
fn duskStepEmpty(p: *const duskm.Patch, tb: duskm.Table, row: u8, col: u8) bool {
    return switch (tb) {
        .morph => p.morph_steps[row].mode == .hold and col == 1,
        .pitch => false, // every pitch step says something (00 IS the root)
        .filter => switch (col) {
            0 => !p.filter_steps[row].set_cutoff,
            1 => !p.filter_steps[row].set_res,
            else => !p.filter_steps[row].set_mode,
        },
    };
}

fn duskStepColor(tb: duskm.Table, col: u8) theme.Rgb {
    return switch (tb) {
        .morph => if (col == 0) theme.fx_col else theme.vol_col,
        .pitch => if (col == 0) theme.fx_col else theme.ins_col,
        .filter => theme.text,
    };
}

fn duskStepText(
    p: *const duskm.Patch,
    tb: duskm.Table,
    row: u8,
    col: u8,
    buf: []u8,
) []const u8 {
    switch (tb) {
        .morph => {
            const s = p.morph_steps[row];
            if (col == 0) return switch (s.mode) {
                .hold => "-",
                .absolute => "=",
                .delta => "+",
            };
            return std.fmt.bufPrint(buf, "{d}", .{s.value}) catch "?";
        },
        .pitch => {
            const s = p.pitch_steps[row];
            if (col == 0) return switch (s.mode) {
                .rel_semitone => "+",
                .abs_note => "=",
                .detune_cents => "~",
                .glide_to => ">",
            };
            return std.fmt.bufPrint(buf, "{d}", .{s.value}) catch "?";
        },
        .filter => {
            const s = p.filter_steps[row];
            return switch (col) {
                0 => std.fmt.bufPrint(buf, "{X:0>3}", .{s.cutoff}) catch "???",
                1 => std.fmt.bufPrint(buf, "{X:0>2}", .{s.res}) catch "??",
                else => blk: {
                    const bits: u8 = @as(u8, @intFromBool(s.lp)) |
                        (@as(u8, @intFromBool(s.bp)) << 1) |
                        (@as(u8, @intFromBool(s.hp)) << 2);
                    break :blk std.fmt.bufPrint(buf, "{X}", .{bits}) catch "?";
                },
            };
        },
    }
}

/// The value-default patch every VOICE cell is compared against (s92):
/// a field still AT this value draws `value_off`. The NAME is not part
/// of the comparison, so `defaultPatch()`'s christening does not matter.
const DUST_DEFAULT: dustm.Patch = .{};

/// One VOICE-face cell: the value in its own dialect, pink when focused.
/// `dim` is the face's own honesty (§6.2): a field that CANNOT apply in
/// the topology the patch is dialed to says so by going grey, and stays
/// editable — dialing a chord interval before switching to chord mode is
/// a normal way to work.
fn dfield(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    f: dustedit.Field,
    dx: usize,
    y: usize,
    wid: usize,
    buf: []u8,
    dim: bool,
) void {
    const s = dustedit.FIELDS[dustedit.indexOf(f)];
    const v = dustedit.value(p, f);
    const text: []const u8 = switch (s.kind) {
        .text => p.nameTrim(),
        .cycle => switch (f) {
            .mode => if (p.voice_mode == .chord) "chord" else "unison",
            .gate_src => if (p.gate_source == .grain) "grain" else "wave tbl",
            .hard_restart => switch (p.hard_restart) {
                .off => "off",
                .soft => "soft",
                .full => "full",
            },
            .amp_src => switch (p.amp_src) {
                .chip => "chip",
                .env_a => "env a",
                .env_b => "env b",
            },
            .amp_trig => if (p.amp_trig == .keep) "keep" else "zero",
            else => "?",
        },
        .flag => if (v != 0) "on" else "--",
        .rate => dustedit.grainRateText(p, buf),
        // A REGISTER READS HEX, CONTIGUOUS — `8800`, never `88 00`
        // (m64, s83): the nibble count is the field's own width.
        .hex => switch (s.nibbles) {
            1 => std.fmt.bufPrint(buf, "{X:0>1}", .{@as(u32, @intCast(v))}) catch "?",
            3 => std.fmt.bufPrint(buf, "{X:0>3}", .{@as(u32, @intCast(v))}) catch "???",
            4 => std.fmt.bufPrint(buf, "{X:0>4}", .{@as(u32, @intCast(v))}) catch "????",
            else => std.fmt.bufPrint(buf, "{X:0>2}", .{@as(u32, @intCast(v))}) catch "??",
        },
        // ... and a QUANTITY reads decimal, signed where it can be
        .dec => std.fmt.bufPrint(buf, "{d}", .{v}) catch "?",
        .sdec => std.fmt.bufPrint(buf, "{s}{d}", .{
            @as([]const u8, if (v > 0) "+" else ""), v,
        }) catch "?",
    };
    // XXXI: `offGrid` — the strip's three stops AND the bottom row hold
    // no field. (The old test named `.strip` and `.syn` only; [OSC] is
    // reached with the FM face showing, never VOICE, so that was safe —
    // the bottom row IS on VOICE, so the one guard names all four.)
    const active = st.ins_focus == .editor and !dustedit.offGrid(st.dust_ed.zone) and
        st.dust_ed.face == .voice and dustedit.slotOf(st.dust_ed.cur).f == f;
    // A DIMMED OR UNTOUCHED VALUE MUST NOT WEAR THE LABEL'S COLOUR
    // (s92, the mixer's s67 rule): a value still at the patch default
    // recedes to grey, so the page says at a glance what has been
    // DIALED — and a field the topology parks goes the same grey. An
    // ADSR digit is judged by its WHOLE register: one dialed nibble
    // brightens all four, because a patchwork inside one contiguous
    // number would read as four numbers.
    const untouched = s.kind != .text and if (f.adsrNib() != null)
        p.adsr[f.voice().?] == DUST_DEFAULT.adsr[f.voice().?]
    else
        v == dustedit.value(&DUST_DEFAULT, f);
    const fg = if (active) theme.bg else if (dim) theme.value_off else switch (s.kind) {
        .flag => if (v != 0) theme.note_col else theme.value_off,
        .text => theme.text_bright,
        else => if (untouched) theme.value_off else theme.text,
    };
    const bg = if (active) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
    if (active and s.kind == .text and st.text_edit)
        widgets.valueChip(c, dx, y, wid, text[0..@min(text.len, wid, st.dust_ed.name_len)], true, true);
}

/// Does the filter TABLE write this field on any step it will reach? The
/// base then no longer applies to it and the face says so by dimming it
/// (§6.2) — which is how you see at a glance which bases are reachable
/// instead of wondering why one of them does nothing.
fn dustFilterWritten(p: *const dustm.Patch, which: enum { cutoff, res, mode, route }) bool {
    const len = p.filter_clock.len;
    if (len == 0) return false;
    for (p.filter[0..@min(len, dustm.TABLE_LEN)]) |s| {
        const hit = switch (which) {
            .cutoff => s.set_cutoff,
            .res => s.set_res,
            .mode => s.set_mode,
            .route => s.set_route,
        };
        if (hit) return true;
    }
    return false;
}

/// THE VOICE FACE (XIII.d, whole): identity, the control clock, the
/// TOPOLOGY row, the three-voice column grid with the chord and the
/// strum in it, the grain window, and the filter the note starts from.
fn drawDustVoice(c: *TextCanvas, st: *const hud.State, p: *const dustm.Patch, w: usize) void {
    _ = w;
    var buf: [64]u8 = undefined;
    const x = DETAIL_X;
    const row0 = DTAB_TOP;
    // s108 — THE AIR (m64: *"when we HAVE the vertical space ... add
    // blank lines after MODE, after PW, and after ON"*). The page is
    // three blocks — what the PATCH is (name, clock, topology), what
    // the OSCILLATOR is (the wave and its width, per voice), and what
    // the NOTE is (envelope, tuning, on/off) — over the chip-wide
    // GRAIN/FILTER pair. One blank line between them, bought only where
    // the window can afford it: at the 80x24 floor the page draws
    // exactly as tight as it did before, because the hint line is the
    // thing it would otherwise walk into.
    const air: usize = if (c.h >= DUST_VOICE_AIR_H) 1 else 0;
    const V: [3]usize = .{ x + 8, x + 18, x + 28 }; // the three voice columns
    const grain = p.gate_source == .grain;
    // XIII.e++ — an ENV owns the level: the chip's envelope is out of
    // the way entirely, and the face says so (§8j's dim table).
    const calc = p.amp_src != .chip;

    c.putStr(x, row0, "NAME", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .name, x + 8, row0, 24, &buf, false);
    // XV — NO CHIP CELL HERE (m64's ruling, s109). The model is the
    // SLOT's, switched on the cockpit's DUST ring beside the arm; a
    // patch says what to play, never what to play it on.

    c.putStr(x, row0 + 1, "CLOCK", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .control_hz, x + 8, row0 + 1, 4, &buf, false);
    c.putStr(x + 13, row0 + 1, "Hz", theme.text_dim, theme.bg);
    c.putStr(x + 34, row0 + 1, "VOL", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .volume, x + 39, row0 + 1, 1, &buf, false);
    // XIII.e+ — the patch's OWN level beside the chip's nibble. Two
    // words apart because they are two different things, and the one
    // on the right is the one the vol column drives.
    c.putStr(x + 42, row0 + 1, "LEVEL", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .amp, x + 48, row0 + 1, 2, &buf, false);

    // ---- THE TOPOLOGY ROW: who the voices are, who owns the gate, and
    // what a note spends before it starts.
    const ty = row0 + 2;
    c.putStr(x, ty, "MODE", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .mode, x + 8, ty, 6, &buf, false);
    c.putStr(x + 16, ty, "GATE", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .gate_src, x + 21, ty, 8, &buf, false);
    // XIII.e++: RESTART dims whole in calc mode — there is no chip
    // envelope left to restart (RETRIG on the ADSR row is its twin).
    c.putStr(x + 31, ty, "RESTART", if (calc) theme.text_dim else theme.chan_hdr, theme.bg);
    dfield(c, st, p, .hard_restart, x + 39, ty, 4, &buf, calc);
    dfield(c, st, p, .hr_ms, x + 44, ty, 3, &buf, calc or p.hard_restart == .off);
    c.putStr(x + 48, ty, "ms", theme.text_dim, theme.bg);

    // ---- the three-voice grid
    const vy = ty + 1 + air; // V1 V2 V3
    const wy = vy + 1; // WAVE, then its eight bits under it
    const py = wy + 2; // PW — the oscillator block's last row
    for (0..3) |v| {
        const hdr = std.fmt.bufPrint(&buf, "V{d}", .{v + 1}) catch "V?";
        c.putStr(V[v], vy, hdr, theme.sid_hdr, theme.bg);
    }
    c.putStr(x, wy, "WAVE", theme.chan_hdr, theme.bg);
    for (0..3) |v| {
        dfield(c, st, p, ([3]dustedit.Field{ .wave1, .wave2, .wave3 })[v], V[v], wy, 2, &buf, false);
        // ... and the byte SPELLED OUT under it, set bits bright: sync
        // and ring are bits of this byte (m64's ruling, s86 — one fact,
        // one owner), so this is where they are taught. The gate slot
        // can never be the patch's, so it draws as a dot.
        for (0..8) |b| {
            const set = (p.wave_base[v] >> @intCast(7 - b)) & 1 != 0;
            const gate = b == 7;
            const ch: u8 = if (set and !gate) dustedit.WAVE_BITS[b] else '.';
            c.put(V[v] + b, wy + 1, ch, if (set and !gate)
                theme.note_col
            else
                theme.dots, theme.bg);
        }
    }
    const rows = [_]struct {
        label: []const u8,
        f: [3]dustedit.Field,
        wid: usize,
        dim: bool,
    }{
        .{ .label = "PW", .f = .{ .pw1, .pw2, .pw3 }, .wid = 3, .dim = false },
        // under a GRAIN gate the window's own pair is what reaches the
        // chip and only the RELEASE nibble of these still applies
        // (§4.4); under a CALC envelope the chip's envelope is not in
        // use at all (§8j) — the cursor hint says which. The four
        // digits are FOUR STOPS drawn as one contiguous register
        // (s92): `atk1` marks the row, the loop below spells the rest.
        .{ .label = "ADSR", .f = .{ .atk1, .atk2, .atk3 }, .wid = 4, .dim = grain or calc },
        .{ .label = "DETUNE", .f = .{ .det1, .det2, .det3 }, .wid = 4, .dim = false },
        .{ .label = "CHORD", .f = .{ .chord1, .chord2, .chord3 }, .wid = 3, .dim = p.voice_mode != .chord },
        .{ .label = "ON", .f = .{ .on1, .on2, .on3 }, .wid = 2, .dim = false },
    };
    const adsr_digits = [3][4]dustedit.Field{
        .{ .atk1, .dec1, .sus1, .rel1 },
        .{ .atk2, .dec2, .sus2, .rel2 },
        .{ .atk3, .dec3, .sus3, .rel3 },
    };
    // PW closes the oscillator block; ADSR opens the note's, one line
    // of air later
    for (rows, 0..) |r, i| {
        const y = py + i + if (i == 0) 0 else air;
        c.putStr(x, y, r.label, if (r.dim) theme.text_dim else theme.chan_hdr, theme.bg);
        if (r.f[0] == .atk1) {
            // one cell per NIBBLE, adjacent, so the cursor (and the
            // pink block) lands on a single digit — `08C0` still reads
            // as one register (the number dialect, s83)
            for (0..3) |v| for (adsr_digits[v], 0..) |df, k|
                dfield(c, st, p, df, V[v] + k, y, 1, &buf, r.dim);
            continue;
        }
        for (0..3) |v| dfield(c, st, p, r.f[v], V[v], y, r.wid, &buf, r.dim);
    }
    // the note block's own rows, named so the trailing units and the
    // two cells that ride them cannot drift off their line
    const ady = py + 1 + air; // ADSR
    const dty = ady + 1; // DETUNE
    const chy = ady + 2; // CHORD
    const ony = ady + 3; // ON
    c.putStr(x + 33, dty, "cents", theme.text_dim, theme.bg);
    c.putStr(x + 33, chy, "semis", theme.text_dim, theme.bg);

    // XIII.e++ — WHO SHAPES THE NOTE, on the ADSR row where the answer
    // belongs (§8j): `chip` is the pair to its left, an ENV owns the
    // level and the pair dims. RETRIG is the calc envelope's own
    // restart question, one cell away; in chip mode it is the dim one.
    // (The grain gate's release-only nuance moved into the ADSR cursor
    // hint — this row's width now carries cells, not a parenthesis.)
    c.putStr(x + 33, ady, "SRC", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .amp_src, x + 37, ady, 5, &buf, false);
    c.putStr(x + 43, ady, "RETRIG", if (calc) theme.chan_hdr else theme.text_dim, theme.bg);
    dfield(c, st, p, .amp_trig, x + 50, ady, 4, &buf, !calc);

    // THE STRUM rides the chord's row: both are how a note ARRIVES, and
    // it applies in every mode - a flam on three detuned saws is free.
    c.putStr(x + 39, chy, "STRUM", theme.chan_hdr, theme.bg);
    dfield(c, st, p, .strum, x + 45, chy, 3, &buf, false);
    c.putStr(x + 49, chy, "ms", theme.text_dim, theme.bg);

    // ---- THE GRAIN WINDOW (§4.4), keyed to the GATE SOURCE and not to
    // the mode: rhythmic gating in unison is a thing you may want.
    const gy = ony + 1 + air;
    c.putStr(x, gy, "GRAIN", if (grain) theme.chan_hdr else theme.text_dim, theme.bg);
    c.putStr(x + 8, gy, "RATE", theme.text_dim, theme.bg);
    dfield(c, st, p, .grain_hz, x + 13, gy, 6, &buf, !grain);
    c.putStr(x + 20, gy, "Hz", theme.text_dim, theme.bg);
    // THE STAGGER (XIII.d+): how far apart the three windows stand, in
    // per cent of the period — the knob that makes a cloud out of a
    // chopper, and a different thing from a table's read PHASE.
    c.putStr(x + 24, gy, "SPREAD", theme.text_dim, theme.bg);
    dfield(c, st, p, .grain_spread, x + 31, gy, 3, &buf, !grain);
    c.putStr(x + 35, gy, "%", theme.text_dim, theme.bg);
    c.putStr(x + 38, gy, "WINDOW", theme.text_dim, theme.bg);
    dfield(c, st, p, .grain_adsr, x + 45, gy, 4, &buf, !grain);

    // ---- the filter the note STARTS from (the table writes over it)
    const fy = gy + 1;
    c.putStr(x, fy, "FILTER", theme.chan_hdr, theme.bg);
    c.putStr(x + 8, fy, "CUT", theme.text_dim, theme.bg);
    dfield(c, st, p, .cutoff, x + 12, fy, 3, &buf, dustFilterWritten(p, .cutoff));
    c.putStr(x + 17, fy, "RES", theme.text_dim, theme.bg);
    dfield(c, st, p, .res, x + 21, fy, 1, &buf, dustFilterWritten(p, .res));
    c.putStr(x + 24, fy, "ROUTE", theme.text_dim, theme.bg);
    dfield(c, st, p, .route, x + 30, fy, 1, &buf, dustFilterWritten(p, .route));
    const mode_written = dustFilterWritten(p, .mode);
    c.putStr(x + 33, fy, "LP", theme.text_dim, theme.bg);
    dfield(c, st, p, .lp, x + 36, fy, 2, &buf, mode_written);
    c.putStr(x + 39, fy, "BP", theme.text_dim, theme.bg);
    dfield(c, st, p, .bp, x + 42, fy, 2, &buf, mode_written);
    c.putStr(x + 45, fy, "HP", theme.text_dim, theme.bg);
    dfield(c, st, p, .hp, x + 48, fy, 2, &buf, mode_written);
    const note = p.filter_clock.on();
    if (note)
        c.putStr(x, fy + 1, "(a dim base is one the FILTER table writes over)", theme.text_dim, theme.bg);
    // XXXI THE BOTTOM ROW, one blank line under the face's last line
    drawRareRow(c, fy + 2 + @intFromBool(note), if (st.ins_focus == .editor and st.dust_ed.zone == .rare) 0 else null);
}

/// How many step rows the tables can show at this height.
pub fn dustRowsVisible(h: usize) usize {
    const top = DTAB_TOP + dustedit.HEAD_ROWS + 1;
    return if (h > top + 3) h - top - 3 else 1;
}

/// Keep the cursor's step on screen — per table, since each one has its
/// own viewport (the caller owns the scroll, the rack's contract).
pub fn dustScrollFollow(
    ed: *dustedit.Editor,
    p: *const dustm.Patch,
    st: *const hud.State,
    h: usize,
) void {
    // (the TABLES half needs only the cursor; the MOD half reads the
    // patch AND the live layers, because how tall its pinned panel is
    // depends on how many lines have something to say)
    if (ed.face == .mod) return dustModScrollFollow(ed, p, st, h);
    if (ed.face == .macro) return dustMacScrollFollow(ed, h);
    if (ed.face != .tables or ed.zone != .steps) return;
    const vis = dustRowsVisible(h);
    const i = @intFromEnum(ed.tab);
    if (ed.row < ed.scroll[i]) ed.scroll[i] = ed.row;
    if (ed.row >= ed.scroll[i] + vis) ed.scroll[i] = @intCast(ed.row + 1 - vis);
}

// ------------------------------------------------------------- THE MOD FACE
//
// XIII.c, m64's ruling (s85): ONE STACKED PAGE THAT SCROLLS, with the
// RESOLUTION panel PINNED at the bottom. The scrolling half is three
// small tables — four LFOs, two DAHDSR envelopes, eight routes — and the
// pinned half is §4.3 made visible: base | held | mod | final, live,
// with the layer that set each value named. When a patch sounds wrong
// that panel says which layer did it; without it, that is a guess.

/// The stack's own lines: a header per block, then its rows, then ONE
/// line of air before the next block (s92, m64's ask — three tables
/// run together read as one). Headers and air are lines but not cursor
/// stops, which is why the two numbering systems exist at all.
const MOD_HDR_LFO: usize = 0;
const MOD_HDR_ENV: usize = dustm.LFOS + 2;
const MOD_HDR_RTE: usize = dustm.LFOS + dustm.MOD_ENVS + 4;
const MOD_LINES: usize = dustm.LFOS + dustm.MOD_ENVS + dustm.MOD_ROUTES + 5;

/// Which stack line a cursor row draws on.
fn modLineOf(row: u8) usize {
    const cell = dustedit.modAt(row, 0);
    return switch (cell.zone) {
        .lfo => MOD_HDR_LFO + 1 + cell.idx,
        .env => MOD_HDR_ENV + 1 + cell.idx,
        .route => MOD_HDR_RTE + 1 + cell.idx,
    };
}

fn modHeaderOf(row: u8) usize {
    return switch (dustedit.modAt(row, 0).zone) {
        .lfo => MOD_HDR_LFO,
        .env => MOD_HDR_ENV,
        .route => MOD_HDR_RTE,
    };
}

/// How many RESOLUTION rows are worth drawing: only parameters a table
/// or a route is actually contributing to (§6.2's own rule). Capped, so
/// a patch that modulates everything cannot eat the knobs above it.
const MOD_RES_MAX: usize = 5;

/// One line of the panel: WHICH parameter, and which VOICES of it are
/// being shown on this line.
///
/// THE COLLAPSE RULE (m64's catch, s85 — *"the pinned panel can only
/// show V1 PWM, right?"*): the SID has three of some things, so a route
/// aimed at `pw_2` has to be visible or the one place that answers
/// "which layer did that" cannot see the route you just dialed. Every
/// voice something contributes to gets a line — and voices whose four
/// columns are IDENTICAL share one, so `pw_all` over three voices that
/// agree stays a single row reading `V1-3` and only splits when the
/// numbers actually differ.
const ModResLine = struct {
    row: dustm.ResRow,
    /// bit per voice
    voices: u3,
    /// the layers, taken from the first voice in the mask
    view: dustm.ResView,
    /// bit per ROUTE reaching those voices — part of the collapse key,
    /// because two voices with the same numbers but different
    /// contributors are two different answers (and while nothing is
    /// sounding the numbers are all dashes, so the contributors are the
    /// ONLY thing telling them apart)
    routes: u8,
};

/// Which routes reach this parameter on this voice.
fn resRoutes(p: *const dustm.Patch, rr: dustm.ResRow, v: usize) u8 {
    var m: u8 = 0;
    for (p.routes, 0..) |rt, i| {
        if (rt.live() and rr.wants(rt.dst, v)) m |= @as(u8, 1) << @intCast(i);
    }
    return m;
}

fn modResLines(
    p: *const dustm.Patch,
    st: *const hud.State,
    out: *[MOD_RES_MAX]ModResLine,
) usize {
    var n: usize = 0;
    for (std.enums.values(dustm.ResRow)) |rr| {
        const nv: usize = if (rr.perVoice()) 3 else 1;
        var pending: u3 = 0; // voices still to place on a line
        var v: usize = 0;
        while (v < nv) : (v += 1) {
            var live = false;
            if (rr.table()) |tb| live = p.clockAt(tb).on();
            if (!live) {
                for (p.routes) |rt| {
                    if (rt.live() and rr.wants(rt.dst, v)) {
                        live = true;
                        break;
                    }
                }
            }
            if (live) pending |= @as(u3, 1) << @intCast(v);
        }
        while (pending != 0 and n < MAX_RES_LINES) {
            const first: usize = @ctz(pending);
            var mask: u3 = @as(u3, 1) << @intCast(first);
            const view = resViewOf(p, st, rr, first);
            const routes = resRoutes(p, rr, first);
            var k = first + 1;
            while (k < nv) : (k += 1) {
                if (pending & (@as(u3, 1) << @intCast(k)) == 0) continue;
                if (!std.meta.eql(resViewOf(p, st, rr, k), view)) continue;
                if (resRoutes(p, rr, k) != routes) continue;
                mask |= @as(u3, 1) << @intCast(k);
            }
            pending &= ~mask;
            if (n < MOD_RES_MAX) {
                out[n] = .{ .row = rr, .voices = mask, .view = view, .routes = routes };
            }
            n += 1;
        }
    }
    return n;
}

/// Everything a line needs, for one voice: the layers off the audio
/// thread with the BASE re-read from the PATCH (a fact of the file, so
/// it is right before a note has ever played).
fn resViewOf(
    p: *const dustm.Patch,
    st: *const hud.State,
    rr: dustm.ResRow,
    voice: usize,
) dustm.ResView {
    var v = st.dust_res[@intFromEnum(rr)][@min(voice, 2)];
    v.base = resBase(p, rr, voice);
    if (!st.dust_res_live) {
        v.held = 0;
        v.mod = 0;
        v.final = 0;
    }
    return v;
}

/// A hard rail on the loop above — the panel is capped for the drawing,
/// but the COUNT keeps going so the header can say how many were left
/// out rather than pretending they do not exist.
const MAX_RES_LINES: usize = dustm.N_RES * 3;

/// The scrolling half's height, and where the pinned panel starts.
fn modPanelTop(p: *const dustm.Patch, st: *const hud.State, h: usize) usize {
    var rows: [MOD_RES_MAX]ModResLine = undefined;
    const n = @min(modResLines(p, st, &rows), MOD_RES_MAX);
    const panel = n + 1; // its own header, always
    const bottom = h -| 3;
    const pinned = bottom -| (panel -| 1);
    // PINNED means never scrolled off, not "always at the floor": where
    // the whole stack fits, the panel sits one line under it and the
    // page reads as one column. It cannot drift, because a stack that
    // fits does not scroll.
    return @min(pinned, DTAB_TOP + MOD_LINES + 1);
}

pub fn dustModScrollFollow(
    ed: *dustedit.Editor,
    p: *const dustm.Patch,
    st: *const hud.State,
    h: usize,
) void {
    if (ed.zone != .steps) return;
    const top = modPanelTop(p, st, h);
    const vis = (top -| 1) -| DTAB_TOP; // one blank line above the panel
    if (vis == 0) return;
    const at = modLineOf(ed.mod_row);
    var s: usize = ed.mod_scroll;
    if (at < s) s = at;
    if (at >= s + vis) s = at + 1 - vis;
    // ... and if the block's own header sits just above the top edge,
    // take it: a row of eight numbers with no labels teaches nothing
    const hdr = modHeaderOf(ed.mod_row);
    if (s == hdr + 1) s = hdr;
    if (s + vis > MOD_LINES) s = MOD_LINES -| vis;
    ed.mod_scroll = @intCast(@min(s, 255));
}

/// One MOD cell: the value in its own dialect, pink when the cursor is
/// on it. `hi` marks a value that is doing something (a shape that is
/// not off, a route that points somewhere) so a dialed page reads at a
/// glance.
fn dmodCell(
    c: *TextCanvas,
    st: *const hud.State,
    row: u8,
    col: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    hi: bool,
) void {
    const ed = &st.dust_ed;
    const on = st.ins_focus == .editor and ed.face == .mod and ed.zone == .steps and
        ed.mod_row == row and ed.mod_col == col;
    // a value on an object that is doing NOTHING is grey, not the
    // label's blue (the mixer's s67 rule, here since s92)
    const fg = if (on) theme.bg else if (hi) theme.text else theme.value_off;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    // an EMPTY cell is one middle dot, and it is written as a CODEPOINT:
    // `putStr` is byte-wise, so a `·` handed to it arrives as `Â·` (the
    // s83 gotcha, and it bit again here)
    if (text.len == 0) {
        c.put(dx, y, 0x00B7, if (on) fg else theme.dots, bg);
        return;
    }
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

/// The eight LFO columns and the eight envelope ones, at their own x.
const MOD_LFO_X = [dustedit.LFO_COLS]usize{ 4, 10, 17, 21, 26, 31, 35, 38 };
const MOD_LFO_W = [dustedit.LFO_COLS]usize{ 5, 6, 3, 4, 4, 3, 2, 5 };
const MOD_ENV_X = [dustedit.ENV_COLS]usize{ 4, 10, 16, 22, 28, 33, 39, 43 };
const MOD_ENV_W = [dustedit.ENV_COLS]usize{ 5, 5, 5, 5, 4, 5, 3, 4 };
const MOD_RTE_X = [dustedit.ROUTE_COLS]usize{ 4, 14, 27, 34 };
const MOD_RTE_W = [dustedit.ROUTE_COLS]usize{ 9, 12, 6, 3 };

fn shortShape(s: dustm.LfoShape) []const u8 {
    return switch (s) {
        .off => "off",
        .tri => "tri",
        .saw_up => "saw+",
        .saw_dn => "saw-",
        .pulse => "sqr",
        .sine => "sine",
        .s_and_h => "s&h",
        .rand_smooth => "rand",
    };
}

fn shortCurve(c: dustm.Curve) []const u8 {
    return switch (c) {
        .lin => "lin",
        .exp => "exp",
        .log => "log",
    };
}

fn shortRouteCurve(c: dustm.RouteCurve) []const u8 {
    return switch (c) {
        .lin => "lin",
        .exp => "exp",
        .log => "log",
        .bipolar => "bip",
    };
}

fn drawDustMod(c: *TextCanvas, st: *const hud.State, p: *const dustm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dust_ed;
    const top = modPanelTop(p, st, c.h);
    const vis = (top -| 1) -| DTAB_TOP;
    const scroll: usize = ed.mod_scroll;

    var ln: usize = scroll;
    while (ln < scroll + vis and ln < MOD_LINES) : (ln += 1) {
        const y = DTAB_TOP + (ln - scroll);
        if (ln == MOD_HDR_LFO) {
            c.putStr(x, y, "LFO", theme.table_hdr, theme.bg);
            const hdr = [dustedit.LFO_COLS][]const u8{ "SHAPE", "RATE", "UNI", "DPTH", "RTRG", "QNT", "PH", "FADE" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_LFO_X[i], y, t, theme.table_hdr, theme.bg);
            continue;
        }
        if (ln == MOD_HDR_ENV) {
            c.putStr(x, y, "ENV", theme.table_hdr, theme.bg);
            const hdr = [dustedit.ENV_COLS][]const u8{ "DLY", "ATK", "HLD", "DEC", "SUS%", "REL", "CRV", "LOOP" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_ENV_X[i], y, t, theme.table_hdr, theme.bg);
            continue;
        }
        if (ln == MOD_HDR_RTE) {
            c.putStr(x, y, "RTE", theme.table_hdr, theme.bg);
            const hdr = [dustedit.ROUTE_COLS][]const u8{ "SOURCE", "DESTINATION", "AMOUNT", "CRV" };
            for (hdr, 0..) |t, i| c.putStr(x + MOD_RTE_X[i], y, t, theme.table_hdr, theme.bg);
            if (x + 38 + 6 < w) c.putStr(x + 38, y, "TARGET", theme.table_hdr, theme.bg);
            continue;
        }
        if (ln < MOD_HDR_ENV) {
            // the line after the block's last row is AIR, not a row
            const idx = ln - MOD_HDR_LFO - 1;
            if (idx < dustm.LFOS) drawModLfo(c, st, p, @intCast(idx), y, &buf);
        } else if (ln < MOD_HDR_RTE) {
            const idx = ln - MOD_HDR_ENV - 1;
            if (idx < dustm.MOD_ENVS) drawModEnv(c, st, p, @intCast(idx), y, &buf);
        } else {
            drawModRoute(c, st, p, @intCast(ln - MOD_HDR_RTE - 1), y, w, &buf);
        }
    }
    // the scroll tells, the tables' own two
    if (scroll > 0) c.putStr(x + 50, DTAB_TOP, "^", theme.text_dim, theme.bg);
    if (scroll + vis < MOD_LINES)
        c.putStr(x + 50, DTAB_TOP + vis - 1, "v", theme.text_dim, theme.bg);

    drawDustRes(c, st, p, top, w, &buf);
}

fn drawModLfo(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    idx: u8,
    y: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const l = &p.lfos[idx];
    const on = l.on();
    const row = dustedit.modRowOf(.lfo, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {c}", .{@as(u8, 'A') + idx}) catch " ?";
    c.putStr(x, y, name, if (on) theme.accent_hot else theme.text_dim, theme.bg);
    const texts = [dustedit.LFO_COLS][]const u8{
        shortShape(l.shape),
        std.fmt.bufPrint(buf[4..16], "{d:.2}", .{l.rate}) catch "?",
        switch (l.rate_mode) {
            .hz => "Hz",
            .per_tick => "/tk",
            .per_row => "/rw",
        },
        std.fmt.bufPrint(buf[16..24], "{s}{d}", .{
            @as([]const u8, if (l.depth > 0) "+" else ""),
            l.depth,
        }) catch "?",
        switch (l.retrig) {
            .free => "free",
            .on_note => "note",
            .on_grain => "grn",
        },
        std.fmt.bufPrint(buf[24..32], "{d}", .{l.quantize}) catch "?",
        std.fmt.bufPrint(buf[32..40], "{X:0>2}", .{l.phase}) catch "??",
        std.fmt.bufPrint(buf[40..52], "{d}", .{l.fade_ms}) catch "?",
    };
    for (texts, 0..) |t, i|
        dmodCell(c, st, row, @intCast(i), x + MOD_LFO_X[i], y, MOD_LFO_W[i], t, on);
}

fn drawModEnv(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    idx: u8,
    y: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const e = &p.mod_envs[idx];
    // an envelope with every time at zero is a CONSTANT — true, dim, and
    // exactly what the hint line says about it
    const shaped = !std.meta.eql(e.*, dustm.ModEnv{});
    const row = dustedit.modRowOf(.env, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {c}", .{@as(u8, 'A') + idx}) catch " ?";
    c.putStr(x, y, name, if (shaped) theme.accent_hot else theme.text_dim, theme.bg);
    const texts = [dustedit.ENV_COLS][]const u8{
        std.fmt.bufPrint(buf[4..12], "{d}", .{e.delay_ms}) catch "?",
        std.fmt.bufPrint(buf[12..20], "{d}", .{e.attack_ms}) catch "?",
        std.fmt.bufPrint(buf[20..28], "{d}", .{e.hold_ms}) catch "?",
        std.fmt.bufPrint(buf[28..36], "{d}", .{e.decay_ms}) catch "?",
        std.fmt.bufPrint(buf[36..44], "{d}", .{e.sustain}) catch "?",
        std.fmt.bufPrint(buf[44..52], "{d}", .{e.release_ms}) catch "?",
        shortCurve(e.curve),
        if (e.loop) "on" else "--",
    };
    for (texts, 0..) |t, i|
        dmodCell(c, st, row, @intCast(i), x + MOD_ENV_X[i], y, MOD_ENV_W[i], t, shaped);
}

fn drawModRoute(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    idx: u8,
    y: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const rt = &p.routes[idx];
    const live = rt.live();
    const row = dustedit.modRowOf(.route, idx);
    const name = std.fmt.bufPrint(buf[0..4], " {d}", .{idx + 1}) catch " ?";
    c.putStr(x, y, name, if (live) theme.accent_hot else theme.rownum, theme.bg);
    const texts = [dustedit.ROUTE_COLS][]const u8{
        rt.src.label(),
        if (rt.dst == .none) "" else rt.dst.label(),
        if (rt.dst == .none) "" else std.fmt.bufPrint(buf[4..16], "{s}{d}", .{
            @as([]const u8, if (rt.amount > 0) "+" else ""),
            rt.amount,
        }) catch "?",
        shortRouteCurve(rt.curve),
    };
    for (texts, 0..) |t, i|
        dmodCell(c, st, row, @intCast(i), x + MOD_RTE_X[i], y, MOD_RTE_W[i], t, live);
    // THE TARGET COLUMN is DERIVED and never editable (§6.2): `pw_1`
    // against `pw_all` misreads at a glance, and the matrix is exactly
    // where that mistake gets made. It goes first when width runs out.
    if (x + 38 + 11 < w) {
        const tgt = rt.dst.target();
        const tfg = if (live) theme.text_dim else theme.value_off;
        c.putRepeat(x + 38, y, @min(w -| (x + 38), 12), ' ', tfg, theme.bg);
        c.putStr(x + 38, y, tgt, tfg, theme.bg);
    }
}

/// THE RESOLUTION PANEL — §4.3 made visible, pinned at the bottom so it
/// is readable while a knob is under your hand. Rows appear only for
/// parameters something is actually contributing to.
fn drawDustRes(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    top: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    var rows: [MOD_RES_MAX]ModResLine = undefined;
    const total = modResLines(p, st, &rows);
    const n = @min(total, MOD_RES_MAX);
    const live = st.dust_res_live;
    c.putStr(x, top, "RESOLUTION", theme.table_hdr, theme.bg);
    if (x + 11 < w) c.putStr(x + 11, top, "V", theme.table_hdr, theme.bg);
    for ([_][]const u8{ "BASE", "HELD", "MOD", "FINAL" }, 0..) |t, i| {
        const cx = x + 14 + i * 6;
        if (cx + t.len < w) c.putStr(cx, top, t, theme.table_hdr, theme.bg);
    }
    if (x + 39 + 4 < w) {
        // the header's own tail says WHY a column is dashes, and where
        // any line the panel had no room for went
        var hb: [40]u8 = undefined;
        // a line the panel had no room for is the surprising fact, so it
        // takes the header first; the dashes already say nothing is
        // sounding without being told
        const tail: []const u8 = if (total > n)
            std.fmt.bufPrint(&hb, "FROM  +{d} more", .{total - n}) catch "FROM"
        else if (!live)
            "(nothing sounding)"
        else
            "FROM";
        c.putStr(x + 39, top, tail, theme.text_dim, theme.bg);
    }
    if (n == 0) {
        c.putStr(x + 11, top, "                                             ", theme.text_dim, theme.bg);
        c.putStr(x + 11, top, "- no table and no route is moving anything yet", theme.text_dim, theme.bg);
        return;
    }
    for (rows[0..n], 0..) |ln, i| {
        const y = top + 1 + i;
        if (y >= c.h -| 2) break;
        const rr = ln.row;
        const v = ln.view;
        c.putStr(x + 1, y, rr.label(), theme.text, theme.bg);
        // WHICH VOICES this line is speaking for — its own little column,
        // because "PW" and "PW on voice 2" are different answers and the
        // panel exists to be unambiguous
        if (x + 13 < w) {
            var vb: [8]u8 = undefined;
            c.putRepeat(x + 10, y, 3, ' ', theme.text_dim, theme.bg);
            c.putStr(x + 10, y, voiceTag(ln.voices, rr.perVoice(), &vb), theme.text_dim, theme.bg);
        }
        // A REGISTER READS HEX, a quantity decimal (the house rule): the
        // pitch row is CENTS and reads decimal; everything else here is
        // a register value and reads hex.
        const hex = rr != .cents;
        const cells = [4]i32{ v.base, v.held, v.mod, v.final };
        for (cells, 0..) |raw, k| {
            const cx = x + 14 + k * 6;
            if (cx + 5 >= w) break;
            const text: []const u8 = if (!live)
                (if (k == 0) fmtRes(buf, raw, hex, false) else "-")
            else if (k == 2)
                fmtRes(buf, raw, hex, true) // the MOD column is signed
            else
                fmtRes(buf, raw, hex, false);
            const col = if (k == 3) theme.accent_hot else if (k == 2 and raw != 0)
                theme.note_col
            else
                theme.text;
            c.putRepeat(cx, y, 5, ' ', col, theme.bg);
            c.putStr(cx, y, text[0..@min(text.len, 5)], col, theme.bg);
        }
        // ... and WHO did it: the step that wrote the held value, then
        // every route that is adding to it
        if (x + 39 < w) {
            var fb: [64]u8 = undefined;
            const from = resFrom(p, rr, ln.routes, v.from, &fb);
            c.putRepeat(x + 39, y, w -| (x + 39), ' ', theme.text_dim, theme.bg);
            c.putStr(x + 39, y, from[0..@min(from.len, w -| (x + 39))], theme.text_dim, theme.bg);
        }
    }
}

/// The voice column: `1`, `2`, `1-3`, `13` — or nothing at all on a row
/// the chip has only one of.
fn voiceTag(mask: u3, per_voice: bool, buf: []u8) []const u8 {
    if (!per_voice) return "-";
    if (mask == 0b111) return "1-3";
    var n: usize = 0;
    for (0..3) |v| {
        if (mask & (@as(u3, 1) << @intCast(v)) == 0) continue;
        if (n < buf.len) {
            buf[n] = '1' + @as(u8, @intCast(v));
            n += 1;
        }
    }
    return buf[0..n];
}

/// A resolution row's BASE, straight off the patch (§4.3 rule 1: the
/// held value is SEEDED from here at note-on).
fn resBase(p: *const dustm.Patch, rr: dustm.ResRow, voice: usize) i16 {
    const v = @min(voice, 2);
    return switch (rr) {
        .pw => @intCast(@min(p.pw[v], 4095)),
        .cutoff => @intCast(@min(p.filter_base.cutoff, 2047)),
        .res => p.filter_base.resonance,
        .cents => 0, // the played note itself; the voice's detune is the VOICE face's
        .vol => p.volume,
        .adsr_a => @intCast((p.adsr[v] >> 12) & 0xF),
        .adsr_d => @intCast((p.adsr[v] >> 8) & 0xF),
        .adsr_s => @intCast((p.adsr[v] >> 4) & 0xF),
        .adsr_r => @intCast(p.adsr[v] & 0xF),
        .amp => p.amp,
    };
}

fn fmtRes(buf: []u8, v: i32, hex: bool, signed: bool) []const u8 {
    if (hex) {
        if (v < 0) return std.fmt.bufPrint(buf[64..], "-{X:0>3}", .{@abs(v)}) catch "?";
        return std.fmt.bufPrint(buf[64..], "{s}{X:0>3}", .{
            @as([]const u8, if (signed and v > 0) "+" else ""),
            @as(u32, @intCast(v)),
        }) catch "?";
    }
    return std.fmt.bufPrint(buf[64..], "{s}{d}", .{
        @as([]const u8, if (signed and v > 0) "+" else ""),
        v,
    }) catch "?";
}

/// The `from` column: the step that set the held value, plus every
/// route contributing to this row. "pulse 0B + lfo_a" is the sentence
/// the panel exists to write.
fn resFrom(
    p: *const dustm.Patch,
    rr: dustm.ResRow,
    routes: u8,
    from: u16,
    buf: []u8,
) []const u8 {
    var n: usize = 0;
    if (from > 0) {
        if (rr.table()) |tb| {
            const nm: []const u8 = switch (tb) {
                .wave => "wave",
                .pitch => "pitch",
                .pulse => "pulse",
                .filter => "filter",
            };
            const s = std.fmt.bufPrint(buf[n..], "{s} {X:0>2}", .{ nm, from - 1 }) catch "";
            n += s.len;
        }
    }
    // only the routes that reach THIS line's voices — a `pw_2` route has
    // no business being named on voice 1's line
    for (p.routes, 0..) |rt, i| {
        if (routes & (@as(u8, 1) << @intCast(i)) == 0) continue;
        const s = std.fmt.bufPrint(buf[n..], "{s}{s}", .{
            @as([]const u8, if (n > 0) " + " else ""),
            rt.src.label(),
        }) catch break;
        n += s.len;
    }
    if (n == 0) return "the patch";
    return buf[0..n];
}

// ----------------------------------------------------------- THE MACRO FACE
//
// XIII.e. What the COLUMN can say to this patch, and where each thing
// it says lands. Seventeen rows of one grid, because they are all the
// same object: VELOCITY's binding at the head, then the sixteen `SFx`
// slots. The last two lines TEACH the pair — `SFx` picks, `Zxx` sends —
// because a command nobody knows the spelling of is not a feature.

const MAC_X = [dustedit.MACRO_COLS]usize{ 4, 17, 30, 37, 44 };
const MAC_W = [dustedit.MACRO_COLS]usize{ 12, 12, 6, 6, 3 };
/// Where the read-only NOW column starts. It goes first when the width
/// runs out, exactly as the route row's TARGET does.
const MAC_NOW_X: usize = 48;
/// header + the seventeen rows
const MAC_LINES: usize = 1 + dustedit.MACRO_ROWS;

/// How many lines the stack can show — two are kept for the teaching
/// block, which is the whole reason the face is legible to somebody who
/// has never typed an `SFx`.
fn macVisible(h: usize) usize {
    const bottom = h -| 5;
    return if (bottom > DTAB_TOP) bottom - DTAB_TOP else 1;
}

pub fn dustMacScrollFollow(ed: *dustedit.Editor, h: usize) void {
    if (ed.zone != .steps) return;
    const vis = macVisible(h);
    if (vis == 0) return;
    const at: usize = @as(usize, ed.mac_row) + 1; // the header is line 0
    var s: usize = ed.mac_scroll;
    if (at < s) s = at;
    if (at >= s + vis) s = at + 1 - vis;
    if (s == 1) s = 0; // take the header when it is one line away
    if (s + vis > MAC_LINES) s = MAC_LINES -| vis;
    ed.mac_scroll = @intCast(@min(s, 255));
}

fn drawDustMacro(c: *TextCanvas, st: *const hud.State, p: *const dustm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dust_ed;
    const vis = macVisible(c.h);
    const scroll: usize = ed.mac_scroll;

    var ln: usize = scroll;
    while (ln < scroll + vis and ln < MAC_LINES) : (ln += 1) {
        const y = DTAB_TOP + (ln - scroll);
        if (ln == 0) {
            const hdr = [dustedit.MACRO_COLS][]const u8{ "LABEL", "DESTINATION", "MIN", "MAX", "CRV" };
            for (hdr, 0..) |t, i| c.putStr(x + MAC_X[i], y, t, theme.table_hdr, theme.bg);
            if (x + MAC_NOW_X + 4 < w)
                c.putStr(x + MAC_NOW_X, y, "NOW", theme.table_hdr, theme.bg);
            continue;
        }
        drawMacRow(c, st, p, @intCast(ln - 1), y, w, &buf);
    }
    if (scroll > 0) c.putStr(x + 46, DTAB_TOP, "^", theme.text_dim, theme.bg);
    if (scroll + vis < MAC_LINES)
        c.putStr(x + 46, DTAB_TOP + vis - 1, "v", theme.text_dim, theme.bg);

    // ---- the two lines that teach the pair ---------------------------
    const ty = c.h -| 4;
    const sel = std.fmt.bufPrint(&buf, "SF{X:0>1} picks the slot   Z00-Z7F sends into it   the selected slot is M{X:0>2}", .{
        @as(usize, st.dust_macro_sel) & 0xF,
        @as(usize, st.dust_macro_sel) + 1,
    }) catch "";
    c.putStr(x, ty, sel[0..@min(sel.len, w -| x)], theme.text_dim, theme.bg);
    const vel = "the vol column is VELOCITY 0-64 (empty = 64) and lands on the VEL row";
    c.putStr(x, ty + 1, vel[0..@min(vel.len, w -| x)], theme.text_dim, theme.bg);
}

fn drawMacRow(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    row: u8,
    y: usize,
    w: usize,
    buf: []u8,
) void {
    const x = DETAIL_X;
    const b = dustedit.bindAt(p, row);
    const live = b.live();
    // the row's own identity, which is not the label: the label is a
    // name you choose, `VEL`/`M01` is where the pattern addresses it
    const tag = if (row == 0)
        "VEL"
    else
        std.fmt.bufPrint(buf[0..4], "M{X:0>2}", .{@as(usize, row)}) catch "M??";
    c.putStr(x, y, tag, if (live) theme.accent_hot else theme.rownum, theme.bg);
    const texts = [dustedit.MACRO_COLS][]const u8{
        if (b.labelTrim().len > 0)
            b.labelTrim()
        else if (row == 0) "velocity" else "",
        if (b.dest == .none) "" else b.dest.label(),
        if (b.dest == .none) "" else std.fmt.bufPrint(buf[8..20], "{s}{d}", .{
            @as([]const u8, if (b.min > 0) "+" else ""),
            b.min,
        }) catch "?",
        if (b.dest == .none) "" else std.fmt.bufPrint(buf[20..32], "{s}{d}", .{
            @as([]const u8, if (b.max > 0) "+" else ""),
            b.max,
        }) catch "?",
        shortBindCurve(b.curve),
    };
    for (texts, 0..) |t, i|
        dmacCell(c, st, row, @intCast(i), x + MAC_X[i], y, MAC_W[i], t, live);

    // THE NOW COLUMN is what the COLUMN is holding this instant, read
    // off the audio thread — the velocity of the note that is playing
    // and the last `Zxx` each macro was sent. A macro nobody has sent
    // anything to shows nothing at all, because that is the difference
    // that decides whether its range applies (§5.4).
    if (x + MAC_NOW_X + 4 >= w) return;
    const now: []const u8 = if (row == 0)
        std.fmt.bufPrint(buf[32..44], "{d}", .{st.dust_vel}) catch ""
    else if (st.dust_macro[@min(row - 1, dustm.MACROS - 1)]) |v|
        std.fmt.bufPrint(buf[32..44], "z{X:0>2}", .{v}) catch ""
    else
        "";
    c.putRepeat(x + MAC_NOW_X, y, @min(w -| (x + MAC_NOW_X), 5), ' ', theme.text_dim, theme.bg);
    c.putStr(x + MAC_NOW_X, y, now, theme.accent_hot, theme.bg);
}

fn dmacCell(
    c: *TextCanvas,
    st: *const hud.State,
    row: u8,
    col: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    hi: bool,
) void {
    const ed = &st.dust_ed;
    const on = st.ins_focus == .editor and ed.face == .macro and ed.zone == .steps and
        ed.mac_row == row and ed.mac_col == col;
    // s166: an OPEN label (column 0) wears the project page's chip
    if (on and col == 0 and st.text_edit)
        return widgets.valueChip(c, dx, y, wid, text[0..@min(text.len, wid, ed.label_len)], true, true);
    // an unbound macro's cells are grey, not the label's blue (s92)
    const fg = if (on) theme.bg else if (hi) theme.text else theme.value_off;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    if (text.len == 0) {
        c.put(dx, y, 0x00B7, if (on) fg else theme.dots, bg);
        return;
    }
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

// --------------------------------------------------------------- THE FM FACE
//
// XXX Phase 2b, layout B (m64's ruling, s173): the patch's `.fm` section —
// the switch and the algorithm, the SID's own three knobs, the algorithm's
// line and its LINKs, then ONE ROW PER OPERATOR and the SID's level under
// the HEARD column. Below 100 columns the operator table scrolls SIDEWAYS
// under the cursor with OP pinned (s92's SCROLL BEFORE SACRIFICE): the
// first column drawn is `dustedit.fmFirstCol` of the cursor and the width,
// nothing remembered (s116's law).

/// the LINK row's slots: the edge's name, then its amount
const FM_LINK_X: usize = 8;
const FM_LINK_SLOT: usize = 16;
const FM_LINK_AMT_DX: usize = 9;

fn drawDustFm(c: *TextCanvas, st: *const hud.State, p: *const dustm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const pane = w -| x;
    const y0 = DTAB_TOP;
    const on = p.fm.on;
    const into_sid = dustedit.fmIntoSid(p);
    // a label is the house's blue while it applies, grey while it cannot
    const lab = struct {
        fn col(lit: bool) Rgb {
            return if (lit) theme.chan_hdr else theme.text_dim;
        }
    }.col;

    // ---- row 0: the switch and the algorithm
    c.putStr(x, y0, "FM", theme.chan_hdr, theme.bg);
    dfmCell(c, st, p, .on, x + 8, y0, 3, &buf, false);
    c.putStr(x + 16, y0, "ALGO", lab(on), theme.bg);
    dfmCell(c, st, p, .algo, x + 22, y0, 10, &buf, !on);

    // ---- row 1: the SID's own three — its pitch, and what its register
    // does at 0 Hz (only where something goes INTO it)
    c.putStr(x, y0 + 1, "CARRIER", lab(on), theme.bg);
    dfmCell(c, st, p, .carrier, x + 8, y0 + 1, 5, &buf, !on);
    c.putStr(x + 16, y0 + 1, "FLOOR", lab(on and into_sid), theme.bg);
    dfmCell(c, st, p, .floor, x + 22, y0 + 1, 7, &buf, !on or !into_sid);
    c.putStr(x + 31, y0 + 1, "LOCK", lab(on and into_sid), theme.bg);
    dfmCell(c, st, p, .lock, x + 36, y0 + 1, 3, &buf, !on or !into_sid);

    // ---- the algorithm's own line, dim — wrapped at a word when the
    // pane is narrower than the sentence (it explains the LINK row)
    const hint = dustedit.fmAlgo(p).hint;
    const room = pane -| 8;
    var hy = y0 + 2;
    if (hint.len <= room or room < 12) {
        c.putStr(x + 8, hy, hint[0..@min(hint.len, room)], theme.text_dim, theme.bg);
    } else {
        var cut = room;
        while (cut > 0 and hint[cut] != ' ') cut -= 1;
        if (cut == 0) cut = room;
        c.putStr(x + 8, hy, hint[0..cut], theme.text_dim, theme.bg);
        hy += 1;
        const rest = std.mem.trimLeft(u8, hint[cut..], " ");
        c.putStr(x + 8, hy, rest[0..@min(rest.len, room)], theme.text_dim, theme.bg);
    }

    // ---- the LINKs: the picked algorithm's edges, and nothing else
    const ly = hy + 1;
    c.putStr(x, ly, "LINK", lab(on), theme.bg);
    const ne = dustedit.fmEdgeCount(p);
    for (0..ne) |k| {
        const sx = x + FM_LINK_X + k * FM_LINK_SLOT;
        if (sx + FM_LINK_AMT_DX + 1 > w) break;
        var nb: [12]u8 = undefined;
        const name = dustedit.fmEdgeName(p, @intCast(k), &nb);
        const cell: dustedit.FmCell = .{ .link = @intCast(k) };
        const off = dustedit.fmCellOff(p, cell);
        c.putStr(sx, ly, name, if (on and !off) theme.text else theme.text_dim, theme.bg);
        dfmCell(c, st, p, cell, sx + FM_LINK_AMT_DX, ly, @min(6, w -| (sx + FM_LINK_AMT_DX)), &buf, !on or off);
    }

    // ---- Phase 3: THE SID IN ROW (m64, s174) — the chip's own targets,
    // one source each: PW and CUT with an amount, SYNC with a source alone
    const iy = ly + 1;
    c.putStr(x, iy, "SID IN", lab(on), theme.bg);
    const ins = [_]struct { name: []const u8, nx: usize, cells: []const dustedit.FmCell, xs: []const usize, ws: []const usize }{
        .{ .name = "PW", .nx = 8, .cells = &.{ .pw_src, .pw_amt }, .xs = &.{ 12, 16 }, .ws = &.{ 3, 5 } },
        .{ .name = "CUT", .nx = 24, .cells = &.{ .cut_src, .cut_amt }, .xs = &.{ 28, 32 }, .ws = &.{ 3, 5 } },
        .{ .name = "SYNC", .nx = 40, .cells = &.{.sync_src}, .xs = &.{45}, .ws = &.{3} },
    };
    for (ins) |t| {
        if (x + t.xs[t.xs.len - 1] + t.ws[t.ws.len - 1] > w) break;
        const live = on and !dustedit.fmCellOff(p, t.cells[0]);
        c.putStr(x + t.nx, iy, t.name, if (live) theme.text else theme.text_dim, theme.bg);
        for (t.cells, t.xs, t.ws) |cell, cx, cw|
            dfmCell(c, st, p, cell, x + cx, iy, cw, &buf, !on or dustedit.fmCellOff(p, cell));
    }

    // ---- THE OPERATOR TABLE: OP pinned, the rest from the first column
    // the cursor needs (all ten from 100 columns up)
    const ty = iy + 2;
    const first = dustedit.fmFirstCol(dustedit.fmTableCol(&st.dust_ed), pane);
    const shown = dustedit.fmColsShown(first, pane);
    const colX = struct {
        fn at(px: usize, f: u8, k: usize) usize {
            return px + dustedit.FM_TAB_OP_W + dustedit.FM_COL_X[k] - dustedit.FM_COL_X[f];
        }
    }.at;
    c.putStr(x, ty, "OP", theme.table_hdr, theme.bg);
    for (first..first + shown) |k|
        c.putStr(colX(x, first, k), ty, dustedit.FM_COL_HDR[k], theme.table_hdr, theme.bg);
    // the scroll says where the rest of the table is
    if (first > 0) c.put(x + dustedit.FM_TAB_OP_W - 2, ty, '<', theme.text_dim, theme.bg);
    if (first + shown < dustedit.FM_OP_COLS) {
        const last = first + shown - 1;
        const ex = colX(x, first, last) + dustedit.FM_COL_W[last] + 1;
        if (ex < w) c.put(ex, ty, '>', theme.text_dim, theme.bg);
    }
    for (0..fm.MAX_OPS) |i| {
        const y = ty + 1 + i;
        const used = on and dustedit.fmOpUsed(p, i);
        const tag = std.fmt.bufPrint(buf[0..4], "OP{d}", .{i + 1}) catch "OP?";
        c.putStr(x, y, tag, if (used) theme.rownum else theme.value_off, theme.bg);
        for (first..first + shown) |k| {
            const cell: dustedit.FmCell = .{ .op = .{ .i = @intCast(i), .col = @enumFromInt(k) } };
            // FDBK and HEARD stay lit on an unused operator: they are the
            // two that would bring it into the sound
            const col_lit = used or (on and (k == @intFromEnum(dustedit.FmCol.fdbk) or
                k == @intFromEnum(dustedit.FmCol.heard)));
            dfmCell(c, st, p, cell, colX(x, first, k), y, dustedit.FM_COL_W[k], &buf, !col_lit or dustedit.fmCellOff(p, cell));
        }
    }
    // ---- the SID: heard (or not) after any bend, under HEARD
    const sy = ty + 1 + fm.MAX_OPS;
    c.putStr(x, sy, "SID", if (on) theme.sid_hdr else theme.value_off, theme.bg);
    const hk: usize = @intFromEnum(dustedit.FmCol.heard);
    const heard_shown = hk >= first and hk < first + shown;
    // ... and its WAVE, READ-ONLY under the operators' WAVE column (m64,
    // s174: "we can not set the sid waveform?"). The VOICE face owns the
    // byte; FM rewrites only the frequency, so what the chip plays is
    // whatever that row (and the wave table) says — shown here, not a
    // second owner of it. It scrolls with WAVE, like every column.
    const note_end = if (heard_shown) colX(x, first, hk) -| 1 else w;
    var nx = x + dustedit.FM_TAB_OP_W;
    if (first == 0) {
        const wave = dustedit.sidWaveText(p, buf[0..48]);
        if (nx + wave.len <= note_end) {
            c.putStr(nx, sy, wave, if (on) theme.text_dim else theme.value_off, theme.bg);
            nx += wave.len + 2;
        }
    }
    const note = "set on VOICE (WAVE row), heard after any bend";
    if (nx + note.len <= note_end)
        c.putStr(nx, sy, note, theme.text_dim, theme.bg)
    else if (nx + "set on VOICE".len <= note_end)
        c.putStr(nx, sy, "set on VOICE", theme.text_dim, theme.bg);
    if (heard_shown)
        dfmCell(c, st, p, .sid_heard, colX(x, first, hk), sy, dustedit.FM_COL_W[hk], &buf, !on or dustedit.fmCellOff(p, .sid_heard));
}

fn dfmCell(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    cell: dustedit.FmCell,
    dx: usize,
    y: usize,
    wid: usize,
    buf: []u8,
    grey: bool,
) void {
    const ed = &st.dust_ed;
    const at = st.ins_focus == .editor and ed.face == .fm and ed.zone == .steps and
        std.meta.eql(dustedit.fmAt(p, ed.fm_row, ed.fm_col), cell);
    const text = dustedit.fmText(p, cell, buf);
    // the switch reads like every flag on these faces: lit when on
    const flag = cell == .on or cell == .lock;
    const fg = if (at)
        theme.bg
    else if (grey)
        theme.value_off
    else if (flag)
        (if (dustedit.fmValue(p, cell) != 0) theme.note_col else theme.value_off)
    else
        theme.text;
    const bg = if (at) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

fn shortBindCurve(cv: dustm.BindCurve) []const u8 {
    return switch (cv) {
        .lin => "lin",
        .exp => "exp",
        .log => "log",
    };
}

/// THE TABLES FACE.
fn drawDustTables(c: *TextCanvas, st: *const hud.State, p: *const dustm.Patch, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.dust_ed;
    const vis = dustRowsVisible(c.h);
    const names = [_][]const u8{ "WAVE", "PITCH", "PULSE", "FILTER" };
    const stride = dtabW(w);

    for (0..dustm.TABLES) |ti| {
        const tb: dustm.Table = @enumFromInt(@as(u2, @intCast(ti)));
        const tx = x + ti * stride;
        if (tx + 4 >= w) break;
        const clock = p.clockAt(tb);
        const here = ed.tab == tb;
        c.putStr(tx, DTAB_TOP - 1, names[ti], if (here) theme.accent_hot else theme.table_hdr, theme.bg);

        // ---- the 3x3 header grid ------------------------------------
        drawDustHead(c, st, clock, tb, tx, &buf);

        // ---- the steps ----------------------------------------------
        const top = DTAB_TOP + dustedit.HEAD_ROWS;
        const scroll: usize = ed.scroll[ti];
        const last = dustedit.appendRow(p, tb);
        var i: usize = 0;
        while (i < vis) : (i += 1) {
            const row = scroll + i;
            if (row > last) break;
            const y = top + i;
            const idx = std.fmt.bufPrint(&buf, "{X:0>2}", .{row}) catch "??";
            // THE PLAYHEAD: where this table's scan actually stands right
            // now. Four of them at four different rows is the whole idea.
            const playing = if (ti < st.dust_scan.len) st.dust_scan[ti] else null;
            const lit = playing != null and playing.? == row;
            c.putStr(tx, y, idx, if (lit) theme.accent_hot else theme.rownum, theme.bg);
            drawDustStep(c, st, p, tb, @intCast(row), tx + 3, y, stride, &buf);
        }
        if (scroll > 0) c.put(tx + stride - 2, DTAB_TOP + dustedit.HEAD_ROWS, '^', theme.text_dim, theme.bg);
        if (last >= scroll + vis) {
            const more = std.fmt.bufPrint(&buf, "+{d}", .{last + 1 - scroll - vis}) catch "+?";
            c.putStr(tx, top + vis - 1, more, theme.text_dim, theme.bg);
        }
    }

    // ---- THE BUDGET ROW (§6.2) --------------------------------------
    // the write budget made visible: push a scan toward 4 kHz and the
    // number climbs BEFORE you hear it.
    const by = c.h - 3;
    const budget = std.fmt.bufPrint(&buf, "{d} writes/s  {d} steps/s  peak {d}/block  DUST{d}", .{
        st.dust_writes, st.dust_steps, st.dust_peak_writes, @as(usize, st.dust_slot) + 1,
    }) catch "";
    c.putStr(x, by, budget[0..@min(budget.len, w -| x)], theme.text_dim, theme.bg);
}

fn dustHeadCell(
    c: *TextCanvas,
    st: *const hud.State,
    tb: dustm.Table,
    hrow: u8,
    hcol: u8,
    dx: usize,
    y: usize,
    wid: usize,
    text: []const u8,
    dim: bool,
) void {
    const ed = &st.dust_ed;
    const on = st.ins_focus == .editor and ed.face == .tables and
        ed.zone == .head and ed.tab == tb and ed.head_row == hrow and ed.head_col == hcol;
    // a clock nothing runs (len 0) shows grey values, not the label's
    // blue (the mixer's s67 rule, here since s92)
    const fg = if (on) theme.bg else if (dim) theme.value_off else theme.text;
    const bg = if (on) theme.focus_bg else theme.bg;
    c.putRepeat(dx, y, wid, ' ', fg, bg);
    c.putStr(dx, y, text[0..@min(text.len, wid)], fg, bg);
}

fn drawDustHead(
    c: *TextCanvas,
    st: *const hud.State,
    clock: *const dustm.TableClock,
    tb: dustm.Table,
    tx: usize,
    buf: []u8,
) void {
    const off = clock.len == 0;
    // line 0: the RATE and its UNIT, then the direction
    const rate = std.fmt.bufPrint(buf[0..24], "{d:.0}", .{clock.rate}) catch "?";
    dustHeadCell(c, st, tb, 0, 0, tx, DTAB_TOP, 4, rate, off);
    const unit: []const u8 = switch (clock.rate_mode) {
        .hz => "Hz",
        .per_tick => "/tk",
        .per_row => "/rw",
    };
    dustHeadCell(c, st, tb, 0, 1, tx + HEAD_C1, DTAB_TOP, 3, unit, off);
    const dir: []const u8 = switch (clock.dir) {
        .fwd => "fwd",
        .rev => "rev",
        .pingpong => "png",
        .random => "rnd",
    };
    dustHeadCell(c, st, tb, 0, 2, tx + HEAD_C2, DTAB_TOP, 3, dir, off);

    // line 1: LEN and the loop it walks — the loop's two numbers sit
    // under the UNIT and end where `fwd` ends (s108: the header is a
    // GRID, so its three lines share a left and a right edge)
    const len = std.fmt.bufPrint(buf[24..40], "L{X:0>2}", .{clock.len}) catch "L??";
    dustHeadCell(c, st, tb, 1, 0, tx, DTAB_TOP + 1, 3, len, off);
    const la = std.fmt.bufPrint(buf[40..48], "{X:0>2}", .{clock.loopA()}) catch "??";
    dustHeadCell(c, st, tb, 1, 1, tx + HEAD_C1, DTAB_TOP + 1, 2, la, off);
    c.putStr(tx + HEAD_C1 + 3, DTAB_TOP + 1, "-", theme.text_dim, theme.bg);
    const lb = std.fmt.bufPrint(buf[48..56], "{X:0>2}", .{clock.loopB()}) catch "??";
    dustHeadCell(c, st, tb, 1, 2, tx + HEAD_W - 2, DTAB_TOP + 1, 2, lb, off);

    // line 2: the three per-voice read offsets, NAMED (s108 — a bare
    // `00 00 00` row says nothing about what it counts) and evenly
    // spread so the last one lands on the line's right edge too
    c.putStr(tx, DTAB_TOP + 2, "OFS", theme.text_dim, theme.bg);
    for (0..3) |v| {
        const ph = std.fmt.bufPrint(buf[56 + v * 8 ..][0..8], "{X:0>2}", .{clock.phase[v]}) catch "??";
        dustHeadCell(c, st, tb, 2, @intCast(v), tx + 4 + v * 3, DTAB_TOP + 2, 2, ph, off or clock.phase[v] == 0);
    }
}

/// One step cell, in its table's own dialect. Past `len` it is the
/// APPEND row — dots that grow a step when typed into (s80's rule).
fn drawDustStep(
    c: *TextCanvas,
    st: *const hud.State,
    p: *const dustm.Patch,
    tb: dustm.Table,
    row: u8,
    dx: usize,
    y: usize,
    stride: usize,
    buf: []u8,
) void {
    const ed = &st.dust_ed;
    const focused = st.ins_focus == .editor and ed.face == .tables and
        ed.zone == .steps and ed.tab == tb and ed.row == row;
    const append = row >= p.clockAt(tb).len;
    const cols = dustedit.stepCols(tb);
    // each table's cell layout inside its column, as (offset, width)
    const lay: [4][2]usize = switch (tb) {
        .wave => .{ .{ 0, 2 }, .{ 3, 0 }, .{ 0, 0 }, .{ 0, 0 } },
        .pitch => .{ .{ 0, 1 }, .{ 1, 5 }, .{ 0, 0 }, .{ 0, 0 } },
        .pulse => .{ .{ 0, 1 }, .{ 1, 4 }, .{ 0, 0 }, .{ 0, 0 } },
        .filter => .{ .{ 0, 3 }, .{ 4, 1 }, .{ 6, 1 }, .{ 8, 1 } },
    };
    var col: u8 = 0;
    while (col < cols) : (col += 1) {
        const on = focused and ed.col == col;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        const wid = lay[col][1];
        const cx = dx + lay[col][0];
        if (append or dustStepEmpty(p, tb, row, col)) {
            // `··` — this step says nothing, and the held value stays
            // where the table last put it (§4.3's hold rule, on screen)
            c.putRepeat(cx, y, wid, if (on) ' ' else '\u{00B7}', if (on) fg else theme.dots, bg);
            continue;
        }
        const text = dustStepText(p, tb, row, col, buf);
        c.putRepeat(cx, y, wid, ' ', fg, bg);
        c.putStr(cx, y, text[0..@min(text.len, wid)], if (on)
            fg
        else
            dustStepColor(p, tb, row, col), bg);
    }
    // the wave column's tell: the waveform bits, so a gate bit that is
    // NOT set can be seen rather than deduced (§6.2). It needs the wide
    // stride; at the 80-column floor the hint line carries it instead.
    if (tb == .wave and !append and stride >= DTAB_W_WIDE) {
        const s = p.wave[row];
        if (!s.hold) {
            var bits: [8]u8 = undefined;
            for (0..8) |b| {
                const set = (s.ctrl >> @intCast(7 - b)) & 1 != 0;
                bits[b] = if (set) dustedit.WAVE_BITS[b] else '.';
            }
            c.putStr(dx + 3, y, bits[0..8], theme.text_dim, theme.bg);
        }
    }
}

/// Does this cell say NOTHING? (A wave/pulse hold, or a filter field
/// whose `set_` flag is off — §4.3 rule 3.)
fn dustStepEmpty(p: *const dustm.Patch, tb: dustm.Table, row: u8, col: u8) bool {
    return switch (tb) {
        .wave => p.wave[row].hold,
        .pitch => false, // every pitch step says something (00 IS the root)
        .pulse => p.pulse[row].mode == .hold and col == 1,
        .filter => switch (col) {
            0 => !p.filter[row].set_cutoff,
            1 => !p.filter[row].set_res,
            2 => !p.filter[row].set_mode,
            else => !p.filter[row].set_route,
        },
    };
}

fn dustStepColor(p: *const dustm.Patch, tb: dustm.Table, row: u8, col: u8) theme.Rgb {
    return switch (tb) {
        .wave => if (p.wave[row].ctrl & 1 != 0) theme.note_col else theme.vol_col,
        .pitch => if (col == 0) theme.fx_col else theme.ins_col,
        .pulse => if (col == 0) theme.fx_col else theme.vol_col,
        .filter => theme.text,
    };
}

fn dustStepText(
    p: *const dustm.Patch,
    tb: dustm.Table,
    row: u8,
    col: u8,
    buf: []u8,
) []const u8 {
    switch (tb) {
        .wave => return std.fmt.bufPrint(buf, "{X:0>2}", .{p.wave[row].ctrl}) catch "??",
        .pitch => {
            const s = p.pitch[row];
            if (col == 0) return switch (s.mode) {
                .rel_semitone => "+",
                .abs_note => "=",
                .detune_cents => "~",
                .glide_to => ">",
            };
            return std.fmt.bufPrint(buf, "{d}", .{s.value}) catch "?";
        },
        .pulse => {
            const s = p.pulse[row];
            if (col == 0) return switch (s.mode) {
                .hold => "-",
                .absolute => "=",
                .delta => "+",
            };
            return std.fmt.bufPrint(buf, "{X:0>3}", .{@as(u16, @intCast(@min(@abs(s.value), 4095)))}) catch "???";
        },
        .filter => {
            const s = p.filter[row];
            return switch (col) {
                0 => std.fmt.bufPrint(buf, "{X:0>3}", .{s.cutoff}) catch "???",
                1 => std.fmt.bufPrint(buf, "{X}", .{s.res}) catch "?",
                2 => blk: {
                    const bits: u8 = @as(u8, @intFromBool(s.lp)) |
                        (@as(u8, @intFromBool(s.bp)) << 1) |
                        (@as(u8, @intFromBool(s.hp)) << 2);
                    break :blk std.fmt.bufPrint(buf, "{X}", .{bits}) catch "?";
                },
                else => std.fmt.bufPrint(buf, "{X}", .{s.route}) catch "?",
            };
        },
    }
}

// ------------------------------------------------------------ SWI detail
//
// THE SWI EDITOR (session 15). The anatomy panel grew a cursor: the
// parameter grid and the three tables are all editable in place, the
// focused field wears the pattern editor's pink block, and the line
// under the tables says in plain language what the byte the cursor
// sits on will DO — m64's rule that the UI explains itself, applied to
// the densest hex in the program.

/// Where a header field draws, relative to the detail pane's left edge.
/// One table drives both the pixels and the cursor, so they cannot
/// drift apart.
const Rect = struct { dx: usize, row: usize, w: usize };

// THE COLUMN GRID (s40, the polish sweep): every parameter row speaks
// the same four anchors — group label at 0, its value at 6, the second
// group's label at 20, its value at 32, the short trailing group at 44.
// ADSR and HARD-RST print as ADJACENT hex nibbles (the pattern grid's
// own idiom — the cursor is the colour, the byte reads as a byte), and
// the vibrato row is the same: amp/rate ARE one byte's nibbles.
const SWI_KIND_DX: usize = LABEL_DX + 10; // past the 8-wide SW name
const SWI_GAUGE_DX: usize = SWI_KIND_DX + 12; // ... and "SID-WIZARD"
const SWI_BTN_DX: usize = SWI_GAUGE_DX + 13; // ... and "SIZE nnn/120"

fn rectOf(f: swiedit.HField) Rect {
    return switch (f) {
        .name => .{ .dx = LABEL_DX, .row = 0, .w = 8 },
        .clear, .clear_notes, .load, .save, .osc => .{ .dx = 0, .row = 0, .w = 0 },

        .ad_a => .{ .dx = 6, .row = 1, .w = 1 },
        .ad_d => .{ .dx = 7, .row = 1, .w = 1 },
        .sr_s => .{ .dx = 8, .row = 1, .w = 1 },
        .sr_r => .{ .dx = 9, .row = 1, .w = 1 },
        .hr_a => .{ .dx = 32, .row = 1, .w = 1 },
        .hr_d => .{ .dx = 33, .row = 1, .w = 1 },
        .hr_s => .{ .dx = 34, .row = 1, .w = 1 },
        .hr_r => .{ .dx = 35, .row = 1, .w = 1 },
        .hr_timer => .{ .dx = 47, .row = 1, .w = 1 },
        .hr_type => .{ .dx = 49, .row = 1, .w = 4 },

        .vib_amp => .{ .dx = 6, .row = 2, .w = 1 },
        .vib_rate => .{ .dx = 7, .row = 2, .w = 1 },
        .vib_delay => .{ .dx = 9, .row = 2, .w = 2 },
        .vib_type => .{ .dx = 12, .row = 2, .w = 4 },
        .octave => .{ .dx = 32, .row = 2, .w = 4 },
        .chord => .{ .dx = 50, .row = 2, .w = 2 },

        .arp_speed => .{ .dx = 6, .row = 3, .w = 2 },
        .ms_pw => .{ .dx = 35, .row = 3, .w = 2 },
        .ms_flt => .{ .dx = 42, .row = 3, .w = 2 },

        .frame1_wf => .{ .dx = 6, .row = 4, .w = 2 },
        .frame1_on => .{ .dx = 9, .row = 4, .w = 2 },
        .reset_pw => .{ .dx = 35, .row = 4, .w = 2 },
        .reset_flt => .{ .dx = 42, .row = 4, .w = 2 },
    };
}

/// The name shares the title row; the parameter rows follow the gap.
fn rowY(row: usize) usize {
    return if (row == 0) DETAIL_TOP else DETAIL_TOP + 1 + row;
}

const TABLE_Y: usize = 10; // first table row (9 = the column titles)

/// THE CHORD COLUMN (s39): with room for a FOURTH column the chord
/// editor rides beside FILTER — the WF-arp program and the chord its
/// $7F calls are edited side by side. Narrower windows keep the IV.4
/// flip (the zone swaps to the chord FACE). One cursor model, two
/// presentations; only the width picks.
const CHORD_COL_DX: usize = 57; // the tables' own 19-stride, continued
const CHORD_COL_W: usize = 16; // the selector's footprint; rows match
const CHORD_COL_MIN_W: usize = 100; // below this the zone flips

/// Table rows that fit: down to the hint line above the separator.
pub fn tableRowsVisible(h: usize) usize {
    // the hint, the footer, and (XXXI) THE BOTTOM ROW with its blank line
    return if (h > TABLE_Y + SWI_FOOT) h - TABLE_Y - SWI_FOOT else 1;
}

/// The rows under the S## tables: the blank line and THE BOTTOM ROW
/// (XXXI), then the hint line and the footer.
const SWI_FOOT: usize = 5;

/// XVIII.i THE LARGE BAND (s141): the pane rows this page's face USES,
/// or null when it fills whatever it is given. Only the S## face
/// answers — its zone is three tables and the chord column, and they
/// END: the row under the longest one is the first the band may take.
/// The sample grid, the I## card and the D##/K## faces lay out to the
/// pane they get, so they keep half. The arithmetic is
/// `tableRowsVisible`'s run backwards: the rows, then the blank row,
/// the hint, the hairline and the footer under them.
pub fn paneRowsUsed(st: *const hud.State, cw: usize) ?usize {
    if (st.page() != .instruments) return null;
    const inst = st.swiSel() orelse return null;
    const wide = cw >= CHORD_COL_MIN_W;
    if (st.ins_focus == .chords and !wide) return null; // the chord FACE takes the zone
    var rows: usize = 1; // the append slot is always a row
    for (swiedit.TABLES) |p| rows = @max(rows, swiedit.rowCount(inst, p) + 1);
    if (wide) {
        // the chord column: its entries, the append slot and the end
        // mark — plus a blank row and the three-line gauge under
        // them while the column holds the cursor (drawChordColumn
        // draws the gauge for the focused column only)
        const v = chordedit.view(st.chords_view, st.chord_ed.chord);
        const gauge: usize = if (st.ins_focus == .chords) 4 else 0;
        rows = @max(rows, v.entries.len + 2 + gauge);
    }
    return TABLE_Y + rows + SWI_FOOT; // the bottom row, its air, the hint and the footer
}

/// Keep the cursor's table row on screen (the caller owns the scroll —
/// same contract as the rack's).
pub fn scrollFollow(ed: *swiedit.Editor, h: usize) void {
    if (ed.cur.pane == .header) return;
    const vis = tableRowsVisible(h);
    if (ed.cur.idx < ed.scroll) ed.scroll = ed.cur.idx;
    if (ed.cur.idx >= ed.scroll + vis) ed.scroll = ed.cur.idx + 1 - vis;
}

fn drawSwiDetail(
    c: *TextCanvas,
    st: *const hud.State,
    inst: *const swinst.SwInstrument,
    src: []const u8,
    w: usize,
) void {
    var buf: [160]u8 = undefined;
    const x = DETAIL_X;
    const ed = &st.swi_ed;
    const focused = st.ins_focus == .editor;
    // XXXI: on THE BOTTOM ROW no table cell is the cursor
    const cur: ?swiedit.Cursor = if (focused and !ed.on_rare) ed.cur else null;

    // ---- title row: the name IS a field, plus the size gauge --------
    c.putStr(x, 2, "NAME", theme.text_dim, theme.bg); // s108: it says so now
    hfield(c, st, .name, inst, &buf, src);
    c.putStr(x + SWI_KIND_DX, 2, "SID-WIZARD", theme.text_dim, theme.bg);
    const gauge = std.fmt.bufPrint(&buf, "SIZE {d}/{d}", .{
        @as(usize, inst.size) + 1, swiedit.MAX_BODY,
    }) catch "";
    const tight = @as(usize, inst.size) + 4 > swiedit.MAX_INST_SIZE;
    c.putStr(x + SWI_GAUGE_DX, 2, gauge, if (tight) theme.accent_hot else theme.text_dim, theme.bg);
    drawSlotSource(c, 2, slotSrcX(
        &screens.SLOT_BTNS_FILE,
        SWI_BTN_DX,
        w,
        srcTail(src, st.swiSelDirty()),
    ), src, st.swiSelDirty());

    // ---- the parameter grid: four anchors, every row (see rectOf) ---
    c.putStr(x, rowY(1), "ADSR", theme.chan_hdr, theme.bg);
    c.putStr(x + 20, rowY(1), "HARD-RST", theme.chan_hdr, theme.bg);
    c.putStr(x + 44, rowY(1), "HR", theme.chan_hdr, theme.bg);
    c.putStr(x, rowY(2), "VIB", theme.chan_hdr, theme.bg);
    c.putStr(x + 20, rowY(2), "OCTAVE", theme.chan_hdr, theme.bg);
    c.putStr(x + 44, rowY(2), "CHORD", theme.chan_hdr, theme.bg);
    c.putStr(x, rowY(3), "ARP", theme.chan_hdr, theme.bg);
    c.putStr(x + 20, rowY(3), "MULTISPEED", theme.chan_hdr, theme.bg);
    c.putStr(x + 32, rowY(3), "pw", theme.text_dim, theme.bg);
    c.putStr(x + 38, rowY(3), "flt", theme.text_dim, theme.bg);
    c.putStr(x, rowY(4), "WF1", theme.chan_hdr, theme.bg);
    c.putStr(x + 20, rowY(4), "TABLE-RESET", theme.chan_hdr, theme.bg);
    c.putStr(x + 32, rowY(4), "pw", theme.text_dim, theme.bg);
    c.putStr(x + 38, rowY(4), "flt", theme.text_dim, theme.bg);
    inline for (comptime std.enums.values(swiedit.HField)) |f| {
        if (f != .name) hfield(c, st, f, inst, &buf, src);
    }
    // the divider the sample editor's pane already wears: parameters
    // above, the programs below
    c.putRepeat(x, rowY(4) + 1, w -| x -| 1, 0x2500, theme.section_rule, theme.bg); // ─

    // ---- the table zone: the three programs + THE CHORD COLUMN ------
    // (IV.4's flip, s39's column: the chord table is the FOURTH column
    // whenever the width affords one; narrower windows keep the flip —
    // walking RIGHT off FILTER swaps the zone for the chord FACE)
    const wide = w >= CHORD_COL_MIN_W;
    if (st.ins_focus == .chords and !wide) {
        drawChordFace(c, st, w);
        return;
    }
    const col_w: usize = 19;
    const tx = [3]usize{ x, x + col_w, x + col_w * 2 };
    c.putStr(tx[0], 9, "WF ARP DET", theme.chan_hdr, theme.bg);
    c.putStr(tx[1], 9, "PULSE", theme.chan_hdr, theme.bg);
    c.putStr(tx[2], 9, "FILTER", theme.chan_hdr, theme.bg);

    const vis = tableRowsVisible(c.h);
    for (swiedit.TABLES, 0..) |p, i|
        drawTable(c, tx[i], inst, p, ed.scroll, vis, cur, &buf);
    if (wide) drawChordColumn(c, st);
    // XXXI THE BOTTOM ROW, one blank line under the table viewport
    drawRareRow(c, c.h -| 3, if (focused and ed.on_rare) 0 else null);

    // ---- what the byte under the cursor DOES ------------------------
    c.endContent(); // XVIII.h: the hint is furniture, not the pane's floor
    if (st.ins_focus == .chords) {
        // wide mode: the chord column holds the cursor — its hint line
        var hbuf: [8]u8 = undefined;
        const v = chordedit.view(st.chords_view, st.chord_ed.chord);
        const row_cur = @min(st.chord_ed.row, v.entries.len + 1);
        // the hint gets the room it has (s143b): the long form where
        // it fits, the compact one where it does not
        const text = chordedit.hint(v, row_cur, st.chord_ed.on_sel, w -| (x + 2), &hbuf);
        c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        c.putStr(x + 2, c.h - 2, text[0..@min(text.len, w -| (x + 2))], theme.text, theme.bg);
    } else if (focused) {
        var hint: [160]u8 = undefined;
        const text = if (ed.on_rare) screens.SHEET_HINT else swiedit.describe(inst, ed.cur, &hint);
        c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
        const room = w -| (x + 2);
        c.putStr(x + 2, c.h - 2, text[0..@min(text.len, room)], theme.text, theme.bg);
        // narrow: the walk's fifth stop still needs its signpost (the
        // wide face IS the signpost — the column sits in plain view)
        if (!wide) {
            c.putStr(w -| 9, 9, "CHORDS ", theme.text_dim, theme.bg);
            c.put(w -| 2, 9, 0x25B6, theme.text_dim, theme.bg); // ▶
        }
    } else {
        // what the keys reach while the RACK holds the cursor — the
        // per-instrument verbs live here, not on a button row
        const vx = drawRackVerbs(c, x, c.h - 2, true);
        c.putStr(vx, c.h - 2, "SH+SPACE all off", theme.text_dim, theme.bg);
    }
}

/// THE CHORD FACE (IV.4): one chord of the ACTIVE table (module's or
/// the session's own, s37), the `CHORD ◀ nn/32 ▶` SELECTOR line on
/// top (the subtune selector's look — m64's ask), rows in the SWI
/// tables' idiom, the end mark as a word. Text layer only: this line
/// IS the ptydrive face. Since s39 this is the NARROW presentation —
/// wide windows keep the tables and draw drawChordColumn instead.
fn drawChordFace(c: *TextCanvas, st: *const hud.State, w: usize) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X;
    const table = st.chords_view;
    const ed = &st.chord_ed;
    const v = chordedit.view(table, ed.chord);
    const n = v.entries.len;

    // the SELECTOR line — cursor colors while the cursor stands on it
    c.putStr(x, 9, "CHORD", theme.chan_hdr, theme.bg);
    const sfg = if (ed.on_sel) theme.focus_fg else theme.accent_hot;
    const sbg = if (ed.on_sel) theme.focus_bg else theme.bg;
    // BOTH numbers hex (s50): a bare decimal count next to a hex label
    // reads as one more hex number — VII.3's own trap, one screen over
    const pick = std.fmt.bufPrint(&buf, "{X:0>2}/{X:0>2}", .{
        ed.chord, chordedit.MAX_CHORD,
    }) catch "";
    c.putRepeat(x + 6, 9, pick.len + 4, ' ', sfg, sbg);
    c.put(x + 6, 9, '\u{25c0}', sfg, sbg); // putStr is byte-wise:
    c.putStr(x + 8, 9, pick, sfg, sbg); //    codepoints go through put()
    c.put(x + 8 + pick.len + 1, 9, '\u{25b6}', sfg, sbg);
    c.putStr(x + 17, 9, if (v.exists) "       " else "(empty)", theme.text_dim, theme.bg);

    const vis = tableRowsVisible(c.h);
    const row_cur = @min(ed.row, n + 1); // n = append slot, n+1 = end mark
    const scroll = if (row_cur >= vis) row_cur - vis + 1 else 0;
    var last: usize = TABLE_Y;
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const row = scroll + i;
        if (row > n + 1) break;
        const y = TABLE_Y + i;
        last = y;
        const on = row == row_cur and !ed.on_sel;
        var rbuf: [40]u8 = undefined;
        const text = chordedit.rowText(v, row, &rbuf);
        const fg = if (on)
            theme.bg
        else if (row == n)
            theme.dots // the append slot's own colour
        else if (row == n + 1)
            theme.pink_dim
        else
            theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x, y, 26, ' ', fg, bg);
        c.putStr(x, y, text[0..@min(text.len, 26)], fg, bg);
    }
    // below the table (m64's rule): the packed-byte gauge + WHO plays
    // a chord — the one teaching that stays
    const gy = last + 2;
    if (gy + 1 < c.h - 2) {
        const gauge = std.fmt.bufPrint(&buf, "table {d}/{d} bytes", .{
            table.len, swmod.CHORDS_CAP,
        }) catch "";
        c.putStr(x, gy, gauge, theme.text_dim, theme.bg);
        c.putStr(x, gy + 1, "played by arp $7F / FX $7x / big-FX 07", theme.text_dim, theme.bg);
    }

    var hbuf: [8]u8 = undefined;
    c.put(x, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
    const text = chordedit.hint(v, row_cur, ed.on_sel, w -| (x + 2), &hbuf); // s143b: the room it has
    c.putStr(x + 2, c.h - 2, text[0..@min(text.len, w -| (x + 2))], theme.text, theme.bg);
}

/// THE CHORD COLUMN (s39): the chord editor AS the fourth table —
/// always on screen when the width affords it, resting or focused, so
/// a $7F in the WF-arp column and the chord it calls sit side by
/// side. Same reducer and cursor model as the narrow FACE, compacter
/// clothes; the byte gauge and the played-by teaching sit BELOW the
/// table (m64's rule) and only while the cursor stands here.
fn drawChordColumn(c: *TextCanvas, st: *const hud.State) void {
    var buf: [96]u8 = undefined;
    const x = DETAIL_X + CHORD_COL_DX;
    const focused = st.ins_focus == .chords;
    const table = st.chords_view;
    const ed = &st.chord_ed;
    const v = chordedit.view(table, ed.chord);
    const n = v.entries.len;

    // the SELECTOR is the column's title row (cursor colors on it)
    c.putStr(x, 9, "CHORD", theme.chan_hdr, theme.bg);
    const on_sel = focused and ed.on_sel;
    const sfg = if (on_sel) theme.focus_fg else theme.accent_hot;
    const sbg = if (on_sel) theme.focus_bg else theme.bg;
    // BOTH numbers hex (s50): a bare decimal count next to a hex label
    // reads as one more hex number — VII.3's own trap, one screen over
    const pick = std.fmt.bufPrint(&buf, "{X:0>2}/{X:0>2}", .{
        ed.chord, chordedit.MAX_CHORD,
    }) catch "";
    c.putRepeat(x + 6, 9, pick.len + 4, ' ', sfg, sbg);
    c.put(x + 6, 9, '\u{25c0}', sfg, sbg); // putStr is byte-wise:
    c.putStr(x + 8, 9, pick, sfg, sbg); //    codepoints go through put()
    c.put(x + 8 + pick.len + 1, 9, '\u{25b6}', sfg, sbg);

    const vis = tableRowsVisible(c.h);
    const row_cur = @min(ed.row, n + 1); // n = append slot, n+1 = end mark
    const scroll = if (focused and row_cur >= vis) row_cur - vis + 1 else 0;
    var last: usize = TABLE_Y;
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const row = scroll + i;
        if (row > n + 1) break;
        const y = TABLE_Y + i;
        last = y;
        const on = focused and row == row_cur and !ed.on_sel;
        var rbuf: [40]u8 = undefined;
        // the column keeps the end mark to its word; the FACE carries
        // the prose ("repeat forever") where the width allows it
        const text: []const u8 = if (row == n + 1)
            (if (v.term == chordedit.LOOP) "  LOOP" else "  RETURN")
        else
            chordedit.rowText(v, row, &rbuf);
        const fg = if (on)
            theme.bg
        else if (row == n)
            theme.dots // the append slot's own colour
        else if (row == n + 1)
            theme.pink_dim
        else
            theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x, y, CHORD_COL_W, ' ', fg, bg);
        c.putStr(x, y, text[0..@min(text.len, CHORD_COL_W)], fg, bg);
    }
    if (!focused) return;
    // below the table, cursor-contextual (the ▸ idiom): the packed
    // gauge + WHO plays a chord — the one teaching that stays (m64)
    const gy = last + 2;
    if (gy + 2 >= c.h - 2) return; // long chord, short window: the ▸ line still teaches
    const gauge = std.fmt.bufPrint(&buf, "table {d}/{d} bytes", .{
        table.len, swmod.CHORDS_CAP,
    }) catch "";
    c.putStr(x, gy, gauge, theme.text_dim, theme.bg);
    c.putStr(x, gy + 1, "played by arp $7F,", theme.text_dim, theme.bg);
    c.putStr(x, gy + 2, "FX $7x / big-FX 07", theme.text_dim, theme.bg);
}

/// One header field: value text in its rect, pink block when focused.
fn hfield(
    c: *TextCanvas,
    st: *const hud.State,
    f: swiedit.HField,
    inst: *const swinst.SwInstrument,
    buf: []u8,
    src: []const u8, // the file this S##/W## came from — the buttons
    //                  yield the title row to it (s108)
) void {
    if (btnIdx(swiedit.SLOT_BTN_FIELDS[0..], f)) |bi| {
        const BTNS: []const screens.SlotBtn = &screens.SLOT_BTNS_FILE;
        // where s39's lone [SAVE] sat, past the SIZE gauge; the free
        // row is 3 (rowY skips it — row 1 lands at 4)
        return drawSlotBtn(c, slotBtnRect(BTNS, bi, SWI_BTN_DX, 2, 3, c.w, srcTail(
            src,
            st.swiSelDirty(),
        )), BTNS[bi], st.ins_focus == .editor and
            st.swi_ed.cur.pane == .header and
            swiedit.slotOf(st.swi_ed.cur.idx).f == f, f == .osc and st.osc_open);
    }
    const r = rectOf(f);
    const x = DETAIL_X + r.dx;
    const y = rowY(r.row);
    const idx = swiedit.indexOf(f);
    const v = swiedit.hvalue(inst, idx);
    const text: []const u8 = switch (f) {
        .name => inst.nameTrim(),
        .clear, .clear_notes, .load, .save => "", // drawn above
        .hr_type => if (v == 1) "STAC" else "NORM",
        .vib_type => switch (v) {
            0 => "INC",
            1 => "NORM",
            2 => "DOWN",
            else => "UP",
        },
        .octave => std.fmt.bufPrint(buf, "{s}{d}", .{
            @as([]const u8, if (inst.octaveShift() < 0) "" else "+"),
            inst.octaveShift(),
        }) catch "?",
        .ms_pw, .ms_flt, .reset_pw, .reset_flt, .frame1_on => if (v == 1) "ON" else "--",
        .vib_delay, .arp_speed, .chord, .frame1_wf => std.fmt.bufPrint(buf, "{X:0>2}", .{v}) catch "??",
        else => std.fmt.bufPrint(buf, "{X:0>1}", .{v}) catch "?",
    };
    const active = st.ins_focus == .editor and st.swi_ed.cur.pane == .header and
        st.swi_ed.cur.idx == idx;
    const fg = if (active) theme.bg else fieldColor(f, v);
    const bg = if (active) theme.focus_bg else theme.bg;
    c.putRepeat(x, y, r.w, ' ', fg, bg);
    c.putStr(x, y, text[0..@min(text.len, r.w)], fg, bg);
    // s166: an OPEN name wears the project page's chip — the caret
    // where the next character lands
    if (active and f == .name and st.text_edit)
        widgets.valueChip(c, x, y, r.w, text[0..@min(text.len, r.w, st.swi_ed.name_len)], true, true);
}

/// Header values speak the panel's palette: switches that are ON read
/// bright, the ones that are off recede.
fn fieldColor(f: swiedit.HField, v: u8) Rgb {
    return switch (f) {
        .name => theme.text_bright,
        .clear, .clear_notes, .load, .save => theme.text_bright,
        .ms_pw, .ms_flt, .reset_pw, .reset_flt, .frame1_on => if (v == 1) theme.note_col else theme.text_dim,
        .hr_type => if (v == 1) theme.accent_hot else theme.text,
        .vib_type => theme.vol_col,
        else => theme.text,
    };
}

fn drawTable(
    c: *TextCanvas,
    x: usize,
    inst: *const swinst.SwInstrument,
    p: swiedit.Pane,
    scroll: usize,
    vis: usize,
    cur: ?swiedit.Cursor,
    buf: []u8,
) void {
    const n = swiedit.rowCount(inst, p);
    const gateoff = swiedit.gateoffRow(inst, p);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const row = scroll + i;
        if (row > n) break;
        const y = TABLE_Y + i;
        const idx_s = std.fmt.bufPrint(buf[0..4], "{X:0>2}", .{row}) catch "??";
        c.putStr(x, y, idx_s, theme.rownum, theme.bg);
        if (row == n) {
            // the APPEND slot: type a digit here and the table grows
            var col: usize = 0;
            while (col < 3) : (col += 1) {
                const on = cur != null and cur.?.pane == p and cur.?.idx == row and cur.?.col == col;
                c.putRepeat(
                    x + 3 + col * 3,
                    y,
                    2,
                    if (on) ' ' else '·',
                    if (on) theme.bg else theme.dots,
                    if (on) theme.accent_pink else theme.bg,
                );
            }
            continue;
        }
        const off = swiedit.rowOffset(inst, p, row);
        const jump = inst.data[off] == swiedit.JUMP;
        var col: usize = 0;
        while (col < 3) : (col += 1) {
            // a jump's operand READS as a row number — the offset it
            // stores is the player's business (SID-Wizard shows it the
            // same way; m64's arp-major.swi catch)
            const v = if (jump and col == 1)
                swiedit.jumpRow(inst, p, inst.data[off + 1])
            else
                inst.data[off + col];
            const on = cur != null and cur.?.pane == p and cur.?.idx == row and cur.?.col == col;
            const s = std.fmt.bufPrint(buf[4..8], "{X:0>2}", .{v}) catch "??";
            c.putStr(
                x + 3 + col * 3,
                y,
                s,
                if (on) theme.bg else cellColor(p, col, inst.data[off], v),
                if (on) theme.accent_pink else theme.bg,
            );
        }
        if (gateoff) |g| {
            if (g == row) c.put(x + 12, y, 0x00AB, theme.accent_hot, theme.bg); // «
        }
    }
    if (scroll > 0) c.put(x + 12, TABLE_Y, '^', theme.text_dim, theme.bg);
    if (n >= scroll + vis) {
        const more = std.fmt.bufPrint(buf[0..16], "+{d}", .{n + 1 - scroll - vis}) catch "+?";
        c.putStr(x, TABLE_Y + vis - 1, more, theme.text_dim, theme.bg);
    }
}

/// Table-byte hues: jumps and chord calls shout, sweeps and NOPs
/// recede, the rest reads as data.
fn cellColor(p: swiedit.Pane, col: usize, cmd: u8, v: u8) Rgb {
    if (col == 2) return theme.fx_col;
    if (col == 0) {
        return switch (p) {
            .wf => if (cmd == 0xFE) theme.accent_hot // jump
            else if (cmd <= 0x0F) theme.text_dim // wait
            else theme.note_col, // waveform
            else => if (cmd == 0xFE) theme.accent_hot // jump
            else if (cmd >= 0x80) theme.note_col // set
            else theme.vol_col, // sweep
        };
    }
    if (p == .wf and cmd != 0xFE) {
        if (v == 0x7F) return theme.accent_hot; // chord call
        if (v == 0x80) return theme.text_dim; // NOP
        if (v >= 0x81 and v <= 0xDF) return theme.ins_col; // absolute pitch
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

// ---------------------------------------------------------------- tests
//
// The detail panes themselves need a whole session to draw, so what is
// tested here is the one piece of arithmetic three of them share: THE
// TITLE ROW'S RIGHT EDGE. It is where s108's bug lived, and the bug was
// invisible to every reducer test because both halves were correct on
// their own — they simply did not know about each other.

const tst = std.testing;

/// The row as text — what the eye would read. An untouched cell reads
/// as the blank it looks like; anything past ASCII (the ellipsis) as a
/// dot, because that is the one glyph these rows can carry.
fn rowText(c: *const TextCanvas, y: usize, out: []u8) []const u8 {
    const n = @min(c.w, out.len);
    for (out[0..n], 0..) |*o, x| {
        const ch = c.cells[y * c.w + x].ch;
        o.* = if (ch == 0) ' ' else if (ch > 127) '.' else @intCast(ch);
    }
    return out[0..n];
}

test "the title row: the buttons yield to the source name, never overlap it" {
    // m64's screenshot, s108: "[SAVE]A[EDIT]for Me, a Toot to You.wav" —
    // the name drew at full length and the button block painted over it.
    // The two are seated by ONE rule now, so sweep every width they
    // could ever share and prove the seam holds at all of them.
    const btns: []const screens.SlotBtn = &screens.SLOT_BTNS_SMP;
    const name = "A Blow for Me, a Toot to You.wav";
    var seen_row = false; // the wide case really is exercised ...
    var seen_wrap = false; // ... and so is the narrow one
    // from the 80-column floor the tracker supports up to a wall of a
    // window: the block's own row is only wide enough at 80 because the
    // pane's left margin is where it wraps to
    var w: usize = 80;
    while (w <= 200) : (w += 1) {
        var c = try TextCanvas.init(tst.allocator, w, 8);
        defer c.deinit();
        const tail = srcTail(name, true);
        for (btns, 0..) |b, i|
            drawSlotBtn(&c, slotBtnRect(btns, i, SMP_BTN_DX, 3, 5, w, tail), b, false, false);
        drawSlotSource(&c, 3, slotSrcX(btns, SMP_BTN_DX, w, tail), name, true);

        var rbuf: [256]u8 = undefined;
        const row = rowText(&c, 3, &rbuf);
        const wrapped = slotBtnRect(btns, 0, SMP_BTN_DX, 3, 5, w, tail).y != 3;
        if (wrapped) seen_wrap = true else seen_row = true;
        // THE PROMISE: a row the buttons KEPT is a row the name is
        // drawn WHOLE on. `srcTail` and `drawSlotSource` count the same
        // columns, so "it fits" and "you can read it" are one fact.
        if (!wrapped) try tst.expect(std.mem.indexOf(u8, row, name) != null);
        // THE BUTTONS ARE WHOLE wherever they landed: the name never
        // reached them (this is the assertion the bug fails)
        const by: usize = if (wrapped) 5 else 3;
        var bbuf: [256]u8 = undefined;
        const brow = rowText(&c, by, &bbuf);
        try tst.expect(std.mem.indexOf(u8, brow, "[CLEAR]") != null);
        try tst.expect(std.mem.indexOf(u8, brow, "[EDIT]") != null);
        // ... and THE NAME IS WHOLE OR ELLIPSIZED, never cut silently
        const star = std.mem.indexOfScalar(u8, row, '*');
        if (std.mem.indexOf(u8, row, name)) |at| {
            // the full name, right-aligned one column off the page's edge
            try tst.expectEqual(w - 1 - name.len, at);
        } else if (star != null) {
            // a cut name ALWAYS wears the mark (the '.' is the ellipsis,
            // which rowText cannot spell)
            try tst.expect(row[w - 2] == '.');
        }
        // the column left of whatever the right edge drew stays blank —
        // the gap `srcTail` reserved, which is what keeps the name off
        // the last `]` when the two share the row
        if (star) |s| try tst.expect(s > 0 and row[s - 1] == ' ');
    }
    try tst.expect(seen_row);
    try tst.expect(seen_wrap);
}

test "the source name: whole when it fits, ellipsized when it does not" {
    const name = "A Blow for Me, a Toot to You.wav";
    // ROOMY: the whole name, right-aligned one column off the edge
    {
        var c = try TextCanvas.init(tst.allocator, 100, 8);
        defer c.deinit();
        drawSlotSource(&c, 3, 40, name, false);
        var rbuf: [128]u8 = undefined;
        const row = rowText(&c, 3, &rbuf);
        try tst.expectEqual(@as(?usize, 100 - 1 - name.len), std.mem.indexOf(u8, row, name));
        try tst.expectEqual(@as(u8, ' '), row[99]); // the last column is the page's
    }
    // TIGHT: the head plus the ellipsis, and nothing past the edge
    {
        var c = try TextCanvas.init(tst.allocator, 60, 8);
        defer c.deinit();
        drawSlotSource(&c, 3, 40, name, true);
        var rbuf: [128]u8 = undefined;
        const row = rowText(&c, 3, &rbuf);
        // room = 59 - 40 - 1 = 18, less the star = 17, less the … = 16
        try tst.expectEqual(@as(?usize, 42), std.mem.indexOf(u8, row, name[0..16]));
        try tst.expectEqual(@as(u8, '*'), row[41]);
        try tst.expectEqual(@as(u21, 0x2026), c.cells[3 * 60 + 58].ch); // …
        try tst.expectEqual(@as(u8, ' '), row[59]); // the page keeps its edge
    }
    // NO ROOM AT ALL: nothing is drawn — a two-letter stub of a filename
    // teaches nothing, and half a word reads as another file
    {
        var c = try TextCanvas.init(tst.allocator, 46, 8);
        defer c.deinit();
        drawSlotSource(&c, 3, 40, name, true);
        var rbuf: [64]u8 = undefined;
        const row = rowText(&c, 3, &rbuf);
        try tst.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, row, '*'));
    }
    // A SLOT WITH NO FILE never pushes a button anywhere
    try tst.expectEqual(@as(usize, 0), srcTail("", true));
    try tst.expect(slotBtnsFit(&screens.SLOT_BTNS_SMP, SMP_BTN_DX, 120, srcTail("", false)));
}

test "the three panes' title rows are laid out from ONE label column" {
    // s108: the NAME label opens every detail pane's title row, so the
    // field and every landmark past it sit LABEL_DX over. If a pane ever
    // hard-codes one of these again, its buttons land on its kind tag.
    try tst.expectEqual(LABEL_DX, itiRectOf(.name).dx);
    try tst.expectEqual(LABEL_DX, smpRectOf(.name).dx);
    try tst.expectEqual(LABEL_DX, rectOf(.name).dx);
    // ... and each pane's buttons start past its own kind tag
    try tst.expect(ITI_BTN_DX >= ITI_KIND_DX + "PARKED (sample mode)".len);
    try tst.expect(SMP_BTN_DX >= SMP_KIND_DX + "PCM SAMPLE".len);
    try tst.expect(SWI_BTN_DX >= SWI_GAUGE_DX + "SIZE 120/120".len);
    // the 80-column floor still wraps all three (the pane is 55 wide)
    const floor = 80;
    try tst.expect(!slotBtnsFit(&screens.SLOT_BTNS_SMP, SMP_BTN_DX, floor, 0));
    try tst.expect(!slotBtnsFit(&screens.SLOT_BTNS_FILE, SWI_BTN_DX, floor, 0));
    // ... and a 120-column window keeps them up when no file is named
    try tst.expect(slotBtnsFit(&screens.SLOT_BTNS_SMP, SMP_BTN_DX, 120, 0));
    try tst.expect(slotBtnsFit(&screens.SLOT_BTNS_FILE, SWI_BTN_DX, 120, 0));
    try tst.expect(slotBtnsFit(&screens.SLOT_BTNS_PLAIN, ITI_BTN_DX, 120, 0));
}

test "the synth banner steps aside before the slot chip does" {
    // s108. The pink DUST/DUSK word is a LABEL; the chip beside it is a
    // control AND a cursor stop (`Zone.syn`, s92's own fix). So the
    // banner is what the row gives up first, and at the 80-column floor
    // the strip row is exactly the one it was before the banner existed.
    // XVIII.h put a SECOND control on that row and s116b sat it BESIDE
    // MACRO, so it rides with the faces: `stripFull` is what the left
    // side costs and the chip has to clear it. XXX.2b gave DUST a fifth
    // face, so each bank has its own (DUSK's four, DUST's five).
    const full = synthStripW(3, "1/4".len, true);
    for ([_]usize{ DUST_OSC_DX, DUSK_OSC_DX }) |osc| {
        const sf = stripFull(osc);
        try tst.expectEqual(@as(usize, 0), synthBannerDx(DETAIL_X, sf, full, 80));
        try tst.expectEqual(BANNER_DX, synthBannerDx(DETAIL_X, sf, full, 120));
        // ... and wherever it IS drawn, the block still clears the strip
        var w: usize = 80;
        while (w <= 200) : (w += 1) {
            const b = synthBannerDx(DETAIL_X, sf, full, w);
            if (b == 0) continue;
            try tst.expect(DETAIL_X + b + sf + full + 1 < w);
        }
    }
    // [OSC] SITS PAST THE LAST FACE AND NOTHING SITS ON IT: DUSK's four
    // faces end at `dx = 31` and the chip opens at 32, the same three
    // columns of air the faces keep between themselves; DUST's FM adds
    // its own five (" FM " and a gap)
    try tst.expectEqual(@as(usize, 32), DUSK_OSC_DX);
    try tst.expect(DUSK_OSC_DX >= 5 + 3 + 6 + 3 + 3 + 3 + 5 + 2);
    try tst.expectEqual(@as(usize, 37), DUST_OSC_DX);
    try tst.expect(DUST_OSC_DX >= 5 + 3 + 6 + 3 + 3 + 3 + 5 + 3 + 2 + 2);
    // AND THE TWO CONTROLS SURVIVE THE 80-COLUMN FLOOR, which is what
    // dropping the `D##` tag buys on DUSK: a stop you can reach but not
    // see is the defect s92 fixed, and XVIII.h added a stop to this row.
    const lean = synthStripW(3, "1/4".len, false);
    try tst.expect(DETAIL_X + stripFull(DUSK_OSC_DX) + lean + 1 < 80);
    try tst.expect(DETAIL_X + stripFull(DUSK_OSC_DX) + full + 1 >= 80); // ... it had to
    // DUST's FM face costs the word `SLOT` at 80 (the third tier, a label
    // again), never the chip: `◀ 1/4 ▶` alone still clears [OSC]
    try tst.expect(DETAIL_X + stripFull(DUST_OSC_DX) + lean + 1 >= 80);
    try tst.expect(DETAIL_X + stripFull(DUST_OSC_DX) + "1/4".len + 4 + 1 < 80);
}

// ------------------------------------------- XVIII.h THE PANE SCROLL

test "the pane scroll: the cursor is never on the edge, and both ends arrive" {
    // A 15-row pane (a 24-row terminal with the band up): rows 2..12
    // are body, 13 the face's hint, 14 the footer (XXVIII A5: the rules
    // under the header and over the footer are gone).
    const h: usize = 15;
    try tst.expectEqual(@as(usize, 11), detailRows(h));

    // NOTHING TO SCROLL: content that ends inside the window holds the
    // pane at 0 wherever the cursor is — the margin never invents room
    // below the last row there is
    try tst.expectEqual(@as(usize, 0), followDetail(2, 12, h));
    try tst.expectEqual(@as(usize, 0), followDetail(12, 12, h));

    // THE I## CARD, which is where m64 found this: the last field is on
    // row 9 and the envelope glance runs to 13, one row past what the
    // window shows. One row of scroll is the whole fix ...
    try tst.expectEqual(@as(usize, 1), followDetail(9, 13, h));
    // ... and with the card's trailing line at 15 the END comes up
    // whole, because it is close enough to (m64: "scroll down
    // completely")
    try tst.expectEqual(@as(usize, 3), followDetail(9, 15, h));
    // walking back up walks the pane back to the top, all the way
    try tst.expectEqual(@as(usize, 0), followDetail(3, 15, h));
    try tst.expectEqual(@as(usize, 0), followDetail(2, 15, h));

    // A LONG TABLE: the end is nowhere near, so it is m64's plain
    // margin — four rows of air under the cursor, never the edge
    const deep: usize = 400;
    const s = followDetail(60, deep, h);
    try tst.expectEqual(@as(usize, 52), s); // the pane starts on row 2 now (XXVIII A5)
    try tst.expect(60 - s + DETAIL_MARGIN < DETAIL_TOP + detailRows(h));

    // THE TWO LAWS, on every pane height from the floor up and every
    // row of every content length: the cursor lands INSIDE the window,
    // and the pane never walks past the last row there is to see.
    for (DETAIL_TOP + DETAIL_TAIL + 1..40) |hh| {
        const rows = detailRows(hh);
        for ([_]usize{ DETAIL_TOP, DETAIL_TOP + 1, DETAIL_TOP + rows, DETAIL_TOP + rows + 5, 200 }) |reach| {
            for (DETAIL_TOP..reach + 1) |cur| {
                const sc = followDetail(cur, reach, hh);
                try tst.expect(cur >= sc + DETAIL_TOP); // on screen ...
                try tst.expect(cur - sc < DETAIL_TOP + rows); // ... and inside
                try tst.expect(sc + DETAIL_TOP + rows <= reach + 1 or sc == 0);
            }
        }
    }

    // AND THE TOP IS ALWAYS REACHABLE: whatever the content, standing
    // on the pane's first row puts the pane at 0
    for (DETAIL_TOP + DETAIL_TAIL + 1..40) |hh|
        try tst.expectEqual(@as(usize, 0), followDetail(DETAIL_TOP, 500, hh));
}
