//! Project page — the DUET COCKPIT (M9): name/author/speed/tempo edit
//! through the form kit, NEW/SAVE/SAVE AS/OPEN buttons, the SID rig +
//! file summary below. The first form-kit consumer; main.zig's projNav
//! drives the form and applies the committed values to the session.
//!
//! Since s60 it is also THE FIRST SCREEN — a launch that names no file
//! lands here — and it reads as THREE CHAPTERS: `── SONG ──` (the
//! song's fields, then its verb rows), `── SETUP ──` (the SIDS table),
//! `── FILES ──` (what the session is made of). `layout()` owns the
//! vertical rhythm for both cockpit shapes; the drawing only asks it
//! where a row goes.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const logoview = @import("logoview.zig");
const widgets = @import("widgets.zig");
const swmod = duet.sid.swmod;
const sidrig = duet.sid.rig;
const chordedit = @import("chordedit.zig"); // XVII.A3 — the PROJECT row's chord count
const TextCanvas = @import("canvas.zig").TextCanvas;

const X: usize = 3;
const VAL_X: usize = 13;
const NAME_W: usize = widgets.TEXT_MAX; // 26, the IT song-name width
const NUM_W: usize = 4;

/// THE SLOT CELL — a synth slot's name plus its ARM switch, the pitch
/// DUST's row has always used and DUSK's two rows share since s108. Four
/// of them end at column 72, so the grid survives the 80-column floor.
const SLOT_W: usize = 15;
const SLOTS_PER_ROW: usize = 4;

pub const Wid = enum(u8) {
    name,
    author,
    // ---- THE SWM SESSION'S OWN SONG FIELDS (s79) -----------------------
    //
    // Their own ids rather than a shape branch on `name`/`author`: those
    // two commit into `sess.module`, which an SWM session has not got,
    // so sharing them would be one `.?` away from a crash and would put
    // "which document is this?" inside every handler. A [SWM] tune's
    // facts are its OWN — the 40-char info field split at the colon,
    // and the three header bytes SID-Wizard lets you set.
    /// The TITLE half of the info field.
    sw_name,
    /// ... and the AUTHOR half. Together they write `AUTHOR:TITLE`.
    sw_author,
    /// `fspeed` 1..8 — player calls per PAL frame (SW's Shift+F/G).
    sw_speed,
    /// The pattern highlight step (SW's Shift+H/J), which since s79 is
    /// what the SWM grid's beat lift actually counts in.
    sw_hilite,
    /// The default pattern length: the length a phrase HAS until
    /// somebody resizes it (`l` on the grid).
    sw_ptnlen,
    new,
    save,
    save_as,
    open,
    speed,
    tempo,
    /// XIX THE SONG LEVEL — IT's own two, on the page at last (neither
    /// was reachable before s117). GLOBAL VOLUME, 0-128: the song's
    /// volume, LIVE (`Vxx`/`Wxx` move the same number) and since XIX
    /// every family's, not the PCM voices' alone.
    gv,
    /// ... and MIXING VOLUME, 0-128: the header's headroom — 48 is IT's
    /// default (-8.5 dB), 128 unity — the one knob that makes the whole
    /// duet louder and travels in the `.it`. They share the AUTHOR row
    /// because the numbers row is full at 80 columns and a row of
    /// their own would cost the 80x24 ladder a DUSK rung.
    mv,
    export_swm,
    /// NEW IT (IV.3, the drop-in-replacement pair): a fresh bare
    /// Impulse Tracker song — pure PCM, no chips armed, SAVE writes
    /// the .it. NEW stays the DUET template (both halves).
    new_it,
    /// NEW SWM…: a fresh SID-Wizard tune from scratch — the session
    /// becomes SWM-only authoring, SAVE writes the file. Since X.7 the
    /// button opens the FORMAT PICKER: `.swm/.sws/.swt/.swq` are four
    /// different tunes (1-4 chips, 3-12 tracks), and one button cannot
    /// carry four verbs. The `…` is the promise that a popup follows.
    new_swm,
    /// CO-PLAY only: the SID half already IS a module — write it
    /// somewhere new. The morphing EXPORT-SWM button's other face,
    /// split out so each lives on its activity's row (m64's three-row
    /// ruling, session 37).
    save_swm_as,
    /// How many PCM columns are live. Purely a view/play number: the
    /// module is 64 wide either way, so lowering it PARKS columns.
    it_chans,
    /// THE CH-HOP: channels per Ctrl+Left/Right in the pattern editor.
    chan_hop,
    /// THE PATTERN HOP: patterns per Ctrl+'+'/Ctrl+'-'. Its twin, one
    /// axis over — a hundred-pattern song wants a bigger stride than a
    /// four-pattern one, and that is a fact about the song.
    pat_hop,
    /// THE SOUNDS SWITCH — IT's instrument/sample mode (header flags
    /// bit 2), which decides what the pattern's ins column NAMES:
    /// SAMPLES plays P## raw, INSTRUMENTS puts I## (note map,
    /// envelopes, NNA) in front. Flipping to SAMPLES PARKS the I##
    /// list — the writer keeps parked instruments in the file, so the
    /// switch needs a receipt, not a warning (I.2d).
    ins_mode,
    /// MOVE THE RIG HOME. A free-form binding (--sid-channels, or any
    /// project written before session 17) sits in the MIDDLE of the
    /// grid; the fixed home is CH53-CH64. Raising IT CHANNELS over a
    /// free-form chip already migrates it, but only as a SIDE EFFECT of
    /// wanting more PCM columns — this is the same move asked for on
    /// purpose. HIDDEN when every live chip is already home, so the
    /// button's presence IS the diagnosis (HISTORY s20).
    home_rig,
    /// THE SAMPLING KNOB (s64, m64's ask): how reSID turns the chip's
    /// ~1 MHz into the device's 48 kHz — FAST / INTERP / RESAMPLE, one
    /// switch for the whole rig. It rides the SIDS header row rather
    /// than a row of its own because the cockpit has exactly zero
    /// vertical slack left at the 80x24 floor (s60's ladder is fully
    /// spent there), and because it belongs to the table it labels.
    quality,
    // one MODEL switch + one PAN switch per chip, in rig order
    chip0,
    chip1,
    chip2,
    chip3,
    pan0,
    pan1,
    pan2,
    pan3,
    /// DUST (XIII) — one ARM switch per SYN slot, in slot order. The
    /// rows sit under the chips in SETUP because that is what they
    /// are: rig inventory, the second kind of chip this session can
    /// own. `internal_docs/DESIGN-DUST.md` §5.1.
    syn0,
    syn1,
    syn2,
    syn3,
    /// XIV — DUSK's eight ARM switches, the SYN row's law one synth
    /// over (much lighter than a reSID, so there are eight).
    dusk0,
    dusk1,
    dusk2,
    dusk3,
    dusk4,
    dusk5,
    dusk6,
    dusk7,
    /// THE BOUNCE (M18): the song leaves the room as audio — opens
    /// the popup ^E owns, beside the SOUNDS switch.
    export_wav,
    /// X.5 — THE PAIRING VERB (s58). OPEN replaces now, so co-play
    /// needs a gesture of its own: `+ CO-PLAY` opens the file dialog
    /// narrowed to the OTHER half, and in a paired session the same
    /// cell becomes its exact inverse, naming the half it will release
    /// (`DROP SWM` / `DROP IT`).
    coplay,
    /// THE COLOUR SCHEMES (s166): which palette the screen wears. The
    /// USER's, never the song's — it lives in the config — so it rides
    /// the first row's free right end (beside SOUNDS or SUBTUNES, s170),
    /// both shapes, and its line says so.
    scheme,
};

/// Chip row `i`'s two widget ids.
pub fn chipWid(i: usize) Wid {
    return @enumFromInt(@intFromEnum(Wid.chip0) + @as(u8, @intCast(i)));
}
pub fn panWid(i: usize) Wid {
    return @enumFromInt(@intFromEnum(Wid.pan0) + @as(u8, @intCast(i)));
}
/// DUST slot `i`'s ARM switch.
pub fn synWid(i: usize) Wid {
    return @enumFromInt(@intFromEnum(Wid.syn0) + @as(u8, @intCast(i)));
}
/// Which DUST slot a widget belongs to, or null.
pub fn widSyn(id: u8) ?usize {
    const s0 = @intFromEnum(Wid.syn0);
    if (id >= s0 and id < s0 + sidrig.MAX_DUST) return id - s0;
    return null;
}

/// DUSK slot `i`'s ARM switch (XIV).
pub fn duskWid(i: usize) Wid {
    return @enumFromInt(@intFromEnum(Wid.dusk0) + @as(u8, @intCast(i)));
}
/// Which DUSK slot a widget belongs to, or null.
pub fn widDusk(id: u8) ?usize {
    const d0 = @intFromEnum(Wid.dusk0);
    if (id >= d0 and id < d0 + sidrig.MAX_DUSK) return id - d0;
    return null;
}

/// Which chip a widget belongs to, or null when it is not a chip row.
pub fn widChip(id: u8) ?usize {
    const c0 = @intFromEnum(Wid.chip0);
    const p0 = @intFromEnum(Wid.pan0);
    if (id >= c0 and id < c0 + sidrig.MAX_SIDS) return id - c0;
    if (id >= p0 and id < p0 + sidrig.MAX_SIDS) return id - p0;
    return null;
}
pub fn widIsPan(id: u8) bool {
    const p0 = @intFromEnum(Wid.pan0);
    return id >= p0 and id < p0 + sidrig.MAX_SIDS;
}

/// Which cockpit widgets have nothing on screen right now, as a mask over
/// the form's widget indices. A PARKED chip's row prints its parked-cell count
/// where the PAN switch would be, so the switch is not there to focus —
/// walking RIGHT onto it lost the cursor entirely, and stepping DOWN from
/// a live chip's PAN landed on a field with no pixels. The rule lives
/// here, next to the drawing that makes it true.
pub fn hiddenMask(st: *const hud.State) u64 {
    // the form has 42 widgets; a 32-bit mask left DUST3/4 and every
    // DUSK switch reachable in a co-play where they are not drawn (s122)
    comptime std.debug.assert(FORM_WIDGETS.len <= 64);
    var m: u64 = 0;
    const owned = fileOwnedChips(st);
    // over the LIVE table, so the bits line up with whichever form is
    // installed (the buttons-only SWM one owns no chip rows and gets 0)
    for (st.proj_form.widgets, 0..) |w, i| {
        // a file-owned chip has no columns, so it can never be "away"
        if (w.id == @intFromEnum(Wid.home_rig) and (owned != null or !rigIsAway(&st.rig)))
            m |= @as(u64, 1) << @intCast(i);
        // the sketch's parenthesized pair: each appears only when its
        // session shape exists (m64's three-row ruling)
        if (w.id == @intFromEnum(Wid.save_swm_as) and st.swm == null)
            m |= @as(u64, 1) << @intCast(i);
        if (w.id == @intFromEnum(Wid.export_swm) and
            !(st.module != null and st.sidChanCount() > 0))
            m |= @as(u64, 1) << @intCast(i);
        // XIII: DUST is STRICT DUET — the rows are not drawn in the
        // `[SWM]`/`[CO]` shapes, nor at a height the ladder could not
        // afford them at, so they must not be focusable there either
        if (widSyn(w.id) != null and synRows(st) == 0)
            m |= @as(u64, 1) << @intCast(i);
        // XIV: DUSK is strict duet too, and its row rides the same
        // ladder — not drawn means not focusable.
        if (widDusk(w.id) != null and duskRows(st) == 0)
            m |= @as(u64, 1) << @intCast(i);
        const ci = widChip(w.id) orelse continue;
        // X.3: the file's count is the rail — a row past it is not a
        // parked chip you could switch on, it is a chip this tune does
        // not have, and the cursor must not be able to stand on it
        if (owned) |n| {
            if (ci >= n) m |= @as(u64, 1) << @intCast(i);
            continue;
        }
        if (widIsPan(w.id) and st.rig.chips[ci].model == null)
            m |= @as(u64, 1) << @intCast(i);
    }
    return m;
}

/// X.5 — WHAT THE PAIRING CELL SAYS RIGHT NOW. One cell, three
/// sentences: add the half this session is missing, or release the half
/// that was added. The label IS the receipt — you read what will happen
/// before you press it, which is what lets one button carry a verb and
/// its inverse without a mode.
pub fn coplayLabel(st: *const hud.State) []const u8 {
    if (st.module != null and st.swm != null)
        return if (st.coplay_guest_it) "DROP IT" else "DROP SWM";
    return if (st.swm != null) "+ CO-PLAY (IT)" else "+ CO-PLAY (SWM...)";
}

/// X.3 — DOES THE FILE OWN THE CHIP COUNT? Non-null in `[SWM]` and
/// `[CO]`, holding the module's own `chips()`; null in a duet, where the
/// count is the user's and each chip comes with three pattern columns.
/// The one predicate the whole shape-aware panel turns on, so the view,
/// the hidden mask and the key handlers cannot disagree about it.
pub fn fileOwnedChips(st: *const hud.State) ?usize {
    const sm = st.swm orelse return null;
    return @min(sm.chips(), sidrig.MAX_SIDS);
}

/// Is any LIVE chip bound somewhere other than its fixed home? The one
/// rule behind the HOME RIG button's existence and its receipt.
pub fn rigIsAway(r: *const sidrig.Rig) bool {
    for (r.chips, 0..) |c, i| {
        if (c.model == null) continue;
        if (!std.mem.eql(u8, &c.chans, &sidrig.homeChans(i))) return true;
    }
    return false;
}

// THE THREE BUTTON ROWS (m64's ruling, session 37 — the drop-in
// replacement cockpit): open+new / save / export, one ACTIVITY per
// line. The parenthesized pair of the sketch — SAVE SWM AS and
// EXPORT SID — appear only when their session shape exists
// (hiddenMask), each on its activity's row.
//
// The FORM ROWS ARE THE DRAWN ROWS (s60): arrows navigate this grid, so
// its order has to be the order the eye reads. The song's NUMBERS moved
// up under AUTHOR — they are the song's fields, and having the three
// verb rows sandwiched between the fields and their own numbers was the
// page's one genuinely arbitrary break. MOVE RIG HOME took the SIDS
// header row it has been DRAWN on since s40, instead of riding the
// numbers row four lines above it.
pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.name), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.ins_mode), .kind = .button, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.scheme), .kind = .cycle, .row = 0, .col = 2 },
    .{ .id = @intFromEnum(Wid.author), .kind = .text, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.gv), .kind = .num, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.mv), .kind = .num, .row = 1, .col = 2 },
    .{ .id = @intFromEnum(Wid.speed), .kind = .num, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.tempo), .kind = .num, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.it_chans), .kind = .num, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.chan_hop), .kind = .num, .row = 2, .col = 3 },
    .{ .id = @intFromEnum(Wid.pat_hop), .kind = .num, .row = 2, .col = 4 },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.new_it), .kind = .button, .row = 3, .col = 2 },
    .{ .id = @intFromEnum(Wid.new_swm), .kind = .button, .row = 3, .col = 3 },
    .{ .id = @intFromEnum(Wid.coplay), .kind = .button, .row = 3, .col = 4 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 4, .col = 1 },
    .{ .id = @intFromEnum(Wid.save_swm_as), .kind = .button, .row = 4, .col = 2 },
    .{ .id = @intFromEnum(Wid.export_wav), .kind = .button, .row = 5, .col = 0 },
    .{ .id = @intFromEnum(Wid.export_swm), .kind = .button, .row = 5, .col = 1 },
    .{ .id = @intFromEnum(Wid.home_rig), .kind = .button, .row = 6, .col = 0 },
    // ... and the SAMPLING switch shares that row: the SIDS header line
    // carries the table's two page-level controls, one at each end
    .{ .id = @intFromEnum(Wid.quality), .kind = .cycle, .row = 6, .col = 1 },
    // THE SIDS TABLE — one row per chip, and the rows exist whether the
    // chip is live or not so the CAP is visible without being hunted for.
    // Both switches are `.cycle`: their label IS their value, so SHIFT+
    // arrows step them like every other value on the page (s59) and ENTER
    // stays the one-way walk it always was.
    .{ .id = @intFromEnum(Wid.chip0), .kind = .cycle, .row = 7, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan0), .kind = .cycle, .row = 7, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip1), .kind = .cycle, .row = 8, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan1), .kind = .cycle, .row = 8, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip2), .kind = .cycle, .row = 9, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan2), .kind = .cycle, .row = 9, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip3), .kind = .cycle, .row = 10, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan3), .kind = .cycle, .row = 10, .col = 1 },
    // ... and DUST's four slots under them (XIII). Same table, same
    // walk: a SYN slot is a chip you cannot buy anywhere else.
    .{ .id = @intFromEnum(Wid.syn0), .kind = .cycle, .row = 11, .col = 0 },
    .{ .id = @intFromEnum(Wid.syn1), .kind = .cycle, .row = 11, .col = 1 },
    .{ .id = @intFromEnum(Wid.syn2), .kind = .cycle, .row = 11, .col = 2 },
    .{ .id = @intFromEnum(Wid.syn3), .kind = .cycle, .row = 11, .col = 3 },
    // ... and DUSK's eight under them (XIV), TWO ROWS OF FOUR since
    // s108 — the DUST row's own grid, one block down. The form rows are
    // the DRAWN rows, so DOWN from DUSK1 lands on DUSK5, which is the
    // cell directly under it.
    .{ .id = @intFromEnum(Wid.dusk0), .kind = .cycle, .row = 12, .col = 0 },
    .{ .id = @intFromEnum(Wid.dusk1), .kind = .cycle, .row = 12, .col = 1 },
    .{ .id = @intFromEnum(Wid.dusk2), .kind = .cycle, .row = 12, .col = 2 },
    .{ .id = @intFromEnum(Wid.dusk3), .kind = .cycle, .row = 12, .col = 3 },
    .{ .id = @intFromEnum(Wid.dusk4), .kind = .cycle, .row = 13, .col = 0 },
    .{ .id = @intFromEnum(Wid.dusk5), .kind = .cycle, .row = 13, .col = 1 },
    .{ .id = @intFromEnum(Wid.dusk6), .kind = .cycle, .row = 13, .col = 2 },
    .{ .id = @intFromEnum(Wid.dusk7), .kind = .cycle, .row = 13, .col = 3 },
};

/// SWM-only sessions: no IT fields to edit — the cockpit is the same
/// three activity rows (same Wid ids, so projNav's handlers serve
/// both) + THE SIDS TABLE, which since X.3 is the same table the duet
/// form carries with the file-owned rows made read-only rather than
/// hidden (it replaced a single whole-rig MODEL switch that could not
/// tell a `.sws`'s two chips apart). SAVE AS is this session's own
/// save-somewhere-new, so the co-play split-out button is absent.
pub const FORM_WIDGETS_SWM = [_]widgets.FormWidget{
    // ITS OWN SONG BLOCK since s79 (m64: *"we can already fill in the
    // song name from the SID-Wizard tune — should also make it editable
    // — else we can not name our tune, author, and what SID WIZARD
    // provides there"*). The page opened on its buttons before, which
    // meant a `.swm` was the one document in DUET you could not NAME.
    .{ .id = @intFromEnum(Wid.sw_name), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.scheme), .kind = .cycle, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.sw_author), .kind = .text, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.sw_speed), .kind = .num, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.sw_hilite), .kind = .num, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.sw_ptnlen), .kind = .num, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.new_it), .kind = .button, .row = 3, .col = 2 },
    .{ .id = @intFromEnum(Wid.new_swm), .kind = .button, .row = 3, .col = 3 },
    .{ .id = @intFromEnum(Wid.coplay), .kind = .button, .row = 3, .col = 4 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 4, .col = 1 },
    .{ .id = @intFromEnum(Wid.export_wav), .kind = .button, .row = 5, .col = 0 },
    // the SIDS header row — the module owns the chip COUNT, never how
    // reSID samples them, so the knob is here in this shape too
    .{ .id = @intFromEnum(Wid.quality), .kind = .cycle, .row = 6, .col = 0 },
    // the module's own chips (X.3) — the rows past its count are hidden
    // by `hiddenMask`, so a 1SID tune walks one row and a .swq four
    .{ .id = @intFromEnum(Wid.chip0), .kind = .cycle, .row = 7, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan0), .kind = .cycle, .row = 7, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip1), .kind = .cycle, .row = 8, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan1), .kind = .cycle, .row = 8, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip2), .kind = .cycle, .row = 9, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan2), .kind = .cycle, .row = 9, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip3), .kind = .cycle, .row = 10, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan3), .kind = .cycle, .row = 10, .col = 1 },
};

// --------------------------------------------------- THE VERTICAL RHYTHM

/// Which cockpit this is: the duet's full form, or the buttons-only
/// `[SWM]` one. The two pages carry different rows above the SETUP
/// rule and nothing else differs, so one layout serves both.
pub const Shape = enum { duet, swm };

/// WHERE EVERY ROW OF THE COCKPIT LANDS — a function of the terminal's
/// HEIGHT alone, computed once as data instead of spelled into the draw
/// code. That is what makes "one blank row under every chapter rule"
/// (m64, s60) a knob rather than a sweep of hand-counted `+1`s, and it
/// is what lets a test walk every height and prove nothing ever writes
/// over the hint line.
///
/// m64's ruling, s60: **a modern terminal is 30+ rows and the design
/// targets that** — 80x24 is a floor we survive, not a floor we design
/// for. So the page is laid out RICH and DEGRADES, dropping in order:
/// the SONG chapter rule, the blank BELOW each rule, the blank ABOVE
/// each rule (s40's). At the floor the result is exactly the packed
/// layout this page had before s60.
pub const Layout = struct {
    /// The `── SONG ──` rule, or null when the height cannot afford it.
    song_rule: ?usize = null,
    name: usize = 0,
    author: usize = 0,
    nums: usize = 0,
    /// The three activity rows: `verbs`, `verbs + 1`, `verbs + 2`.
    verbs: usize = 0,
    /// `[SWM]` only: the two lines that explain the shape.
    prose: usize = 0,
    setup_rule: usize = 0,
    /// The SIDS header; the chip rows follow, then the describe line.
    sids: usize = 0,
    files_rule: usize = 0,
    /// The first inventory row (IT SONG, or the SWM line in `[SWM]`).
    files: usize = 0,
    /// The last row this page paints — everything below belongs to the
    /// ▸ hint (`h - 2`) and the footer (XXVIII A5: no page rule).
    last: usize = 0,
};

pub fn layout(h: usize, shape: Shape, chip_rows: usize) Layout {
    return layoutRows(h, shape, chip_rows, 0);
}

/// ... and with DUST's own rows under the chips (XIII). `syn_rows` is 0
/// in every shape that cannot arm a slot, which is what keeps the
/// pre-DUST page exactly where it was on every height.
pub fn layoutRows(h: usize, shape: Shape, chip_rows: usize, syn_rows: usize) Layout {
    // the TALLEST inventory each shape has (the duet's is co-play's four
    // rows), so a caller that does not know the session still gets a
    // page that fits the room it asks for
    return layoutInv(h, shape, chip_rows, syn_rows, invRows(shape, true));
}

/// HOW MANY ROWS THE FILES CHAPTER LISTS (s108, shortened by XVII.A3).
/// A duet's inventory is IT SONG + PROJECT, with the module's own row
/// between them ONLY in co-play; the `[SWM]` page lists the module and
/// the project. Until s108 the duet always paid for four, holding the
/// module's row blank when there was no module — and a blank row INSIDE
/// a chapter reads as a hole, not as air. Giving it back is what buys
/// DUSK its second switch row at the same height.
///
/// XVII.A3 took one more: the SWI POOL row was a FILES row for
/// something that has no files any more, so its inventory moved onto
/// the PROJECT line's own counts, where the chords and the two synth
/// banks already needed saying.
pub fn invRows(shape: Shape, has_swm: bool) usize {
    if (shape == .swm) return 2;
    return if (has_swm) 3 else 2;
}

/// ... and with the FILES chapter's true height. The ladder has to walk
/// the page the drawing will actually paint: a rung that fits only
/// because it counted a row nobody draws is a rung that overwrites the
/// hint line.
/// What a fitting page leaves under its last row: a clear row, the ▸
/// hint and the footer (XXVIII A5 took the page rule out of it).
pub const BELOW: usize = 3;

pub fn layoutInv(h: usize, shape: Shape, chip_rows: usize, syn_rows: usize, inv_rows: usize) Layout {
    var chapters = true; // the SONG rule
    var air: usize = 1; // the blank BELOW a rule (m64's s60 ask)
    var lead: usize = 1; // ... and the one ABOVE it (m64's s40 ask)
    while (true) {
        const l = build(shape, chip_rows + syn_rows, chapters, lead, air, inv_rows);
        if (l.last + BELOW <= h) return l;
        if (chapters) {
            chapters = false;
        } else if (air > 0) {
            air = 0;
        } else if (lead > 0) {
            lead = 0;
        } else return l; // below the floor: draw it and let it clip
    }
}

fn build(shape: Shape, chip_rows: usize, chapters: bool, lead: usize, air: usize, inv_rows: usize) Layout {
    var l = Layout{};
    var y: usize = hud.BODY_TOP; // under the header band
    // BOTH SHAPES OPEN ON THE SONG BLOCK since s79 — a `.swm` has a
    // name, an author and settings of its own, and the page that used
    // to start at the buttons was the reason you could not type them.
    if (chapters) {
        y += lead;
        l.song_rule = y;
        y += 1 + air;
    }
    l.name = y;
    l.author = y + 1;
    l.nums = y + 2;
    y += 3 + lead; // the fields, then a breath before the verbs
    l.verbs = y;
    y += 3;
    if (shape == .swm) { // ... and the two lines that explain the shape
        y += lead;
        l.prose = y;
        y += 2;
    }
    y += lead;
    l.setup_rule = y;
    y += 1 + air;
    l.sids = y;
    y += 1 + chip_rows + 1; // the header, the chips, the describe line
    y += lead;
    l.files_rule = y;
    y += 1 + air;
    l.files = y;
    // ... and the last row is the last row of that inventory — the
    // PROJECT line, in both shapes
    l.last = y + inv_rows -| 1;
    return l;
}

/// THE LAYOUT THIS SESSION'S COCKPIT IS DRAWN WITH — shape and chip
/// count read off the state, so the text pass and the pixel pass cannot
/// disagree about where the page ends.
pub fn layoutFor(st: *const hud.State, h: usize) Layout {
    if (st.module == null) return layout(h, .swm, fileOwnedChips(st) orelse 1);
    return layoutInv(
        h,
        .duet,
        fileOwnedChips(st) orelse sidrig.MAX_SIDS,
        synRowsFor(st, h) + duskRowsFor(st, h),
        invFor(st),
    );
}

/// The FILES height THIS session draws — the one number the layout, the
/// two synth ladders and the drawing all have to agree on.
fn invFor(st: *const hud.State) usize {
    return invRows(if (st.module == null) .swm else .duet, st.swm != null);
}

/// HOW MANY SYN ROWS THIS SESSION'S SETUP TABLE WANTS (XIII): one for
/// the four switches, and one more for the sentence that only exists
/// while a slot is armed. NONE outside a duet — DUST is STRICT DUET
/// (ruling 4), and a row that could only ever refuse is furniture. The
/// refusal still exists on the door you CAN reach (`cycleDustSlot`),
/// where it can name the shape that works.
fn synWant(st: *const hud.State) usize {
    if (st.module == null or st.swm != null) return 0;
    return if (st.rig.dustCount() > 0) 2 else 1;
}

/// ... and how many it can AFFORD at this height. THE LADDER, one rung
/// longer (s60's own philosophy: the page is laid out RICH and
/// DEGRADES): the sentence goes first, then the switch row. Since s108
/// the switch row survives even the 80x24 floor — the blank FILES row
/// an unpaired session used to hold went back to the ladder, and this
/// is what it bought. `hiddenMask` reads the same number, so a switch
/// that is not DRAWN can never be FOCUSED either.
pub fn synRowsFor(st: *const hud.State, h: usize) usize {
    var want = synWant(st);
    const chips = fileOwnedChips(st) orelse sidrig.MAX_SIDS;
    const inv = invFor(st);
    while (want > 0) : (want -= 1) {
        if (layoutInv(h, .duet, chips, want, inv).last + BELOW <= h) return want;
    }
    return 0;
}

pub fn synRows(st: *const hud.State) usize {
    return synRowsFor(st, st.proj_h);
}

/// XIV — DUSK's own rows: the SYN ladder one block down. The younger
/// block gives way first (its rows are computed with the SYN rows
/// already seated), so the 80x24 floor is the one height that still
/// draws no DUSK at all.
///
/// s108 — THREE RUNGS NOW, because the switches take TWO rows of four
/// (the DUST row's shape) instead of one row of eight: both rows and
/// the armed sentence, both rows alone, and at the tightest rung a
/// single line of eight compact cells. That last one is not the pretty
/// page, but every slot still has a switch you can reach — the
/// alternative is four slots this height cannot arm at all.
fn duskWant(st: *const hud.State) usize {
    if (st.module == null or st.swm != null) return 0;
    return if (st.rig.duskCount() > 0) 3 else 2;
}

pub fn duskRowsFor(st: *const hud.State, h: usize) usize {
    var want = duskWant(st);
    const chips = fileOwnedChips(st) orelse sidrig.MAX_SIDS;
    const syn = synRowsFor(st, h);
    const inv = invFor(st);
    while (want > 0) : (want -= 1) {
        if (layoutInv(h, .duet, chips, syn + want, inv).last + BELOW <= h) return want;
    }
    return 0;
}

pub fn duskRows(st: *const hud.State) usize {
    return duskRowsFor(st, st.proj_h);
}

/// THE FREE BAND — the text rows the wordmark may stand in: everything
/// under the last chapter and above the ▸ hint, with CLEAR ROWS at each
/// end so the mark sits IN the room rather than against a row of facts
/// or on top of the hint line. Null when the height leaves no room at
/// all, which is the 80x24 floor's answer and has to stay that way — a
/// page with nothing to spare spares nothing.
///
/// `rung` is THE LADDER (s63, m64: *"I see the logo now often not
/// visible ... I also feel the logo has the space most likely"*, and he
/// was right: at 36 rows the cockpit ends with four empty rows under it
/// and the mark was taking two of them as clearance, then failing to
/// fit in the other two). Rung 0 is the roomy seat the wordmark shipped
/// with; each rung gives one clear row back, because a mark DRAWN a row
/// from the hint says more than a mark not drawn at all. The caller
/// walks the rungs and takes the first that fits.
pub const MARK_RUNGS: usize = 3;

pub fn markBand(rows: usize, l: Layout, rung: usize) ?struct { top: usize, bot: usize } {
    // rows - 2 is the ▸ hint; rung 0 keeps two rows off it, rung 1 one,
    // rung 2 none. The mark and the hint are never on the same ROW in
    // any of them — what is being spent here is air, not safety.
    const bot_off: usize = if (rung >= 2) 2 else if (rung >= 1) 3 else 4;
    const top = l.last + if (rung >= 2) @as(usize, 1) else 2;
    const bot = rows -| bot_off;
    if (bot <= top) return null;
    return .{ .top = top, .bot = bot };
}

/// THE WORDMARK (s60, m64: *"let's try a dim DUET wordmark"*). The
/// cockpit is the first screen now, and on a modern terminal its
/// chapters end well above the hint line — room that read as a page
/// which STOPPED rather than one that ends. The logotype fills it at a
/// whisper: `logoview.drawMark` seats it bottom-right of the free band,
/// which is everything under the last chapter and above the ▸ line.
///
/// The band is computed from the SAME layout the text pass drew, so the
/// mark can never crowd a row — and when the height leaves no band (the
/// 80x24 floor, or a `.swq`'s four chip rows on a short window) the
/// fit fails and nothing is drawn at all.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (st.page() != .project) return;
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const cols: usize = @intCast(f.w);
    if (rows < 8 or cols < 20) return;
    const l = layoutFor(st, rows);
    // the box's RIGHT edge is where the section rules end, so the mark
    // is aligned to the page rather than to the window; its width is
    // capped so a tall terminal grows a signature, not a poster
    const span: usize = @intFromFloat(@as(f32, @floatFromInt(cols)) * theme.logo_mark_width);
    const box_w = @min(cols -| X -| 2, span);
    // THE LADDER, twice: the CRISP size wherever it fits — air spent
    // before sharpness — and only if no rung can hold it, the rungs
    // below 1:1 in the roomiest band the page has. Trying `.reduced`
    // per rung instead would draw a small mark in a generous band while
    // a tighter one had room for the real thing.
    for ([_]logoview.MarkFit{ .crisp, .reduced }) |fit| {
        for (0..MARK_RUNGS) |rung| {
            const band = markBand(rows, l, rung) orelse continue;
            if (logoview.drawMark(
                f,
                @intCast(cols -| 2 -| box_w),
                @intCast(band.top * 2),
                @intCast(box_w),
                @intCast((band.bot - band.top) * 2),
                theme.logo_mark,
                fit,
            )) return;
        }
    }
}

/// Where the cursor starts when the cockpit is the FIRST screen (s60).
/// A bare launch has no name worth editing and no file to save; what it
/// has is a user about to open something — so main puts the focus on
/// OPEN, whose ▸ hint is the one sentence a fresh session needs.
pub fn focusOf(list: []const widgets.FormWidget, id: Wid) usize {
    for (list, 0..) |w, i| {
        if (w.id == @intFromEnum(id)) return i;
    }
    return 0;
}

/// The EXPORT SID button names the FILE the rig will actually produce
/// — a two-chip duet exports .sws, and a button that still said ".SWM"
/// would be the last thing you read before finding out otherwise. (The
/// old morphing button's other face is `save_swm_as`, its own widget
/// on the save row since the three-row ruling.)
fn swmButtonLabel(st: *const hud.State, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "EXPORT SID -> {s}", .{
        swExtUpper(st.rig.activeCount(), buf[24..]),
    }) catch "EXPORT SID -> .SWM";
}

/// ".SWS" — the extension as the chrome spells it.
fn swExtUpper(chips: usize, buf: []u8) []const u8 {
    const e = swExt(chips);
    const n = @min(e.len, buf.len);
    for (buf[0..n], e[0..n]) |*o, c| o.* = std.ascii.toUpper(c);
    return buf[0..n];
}

/// Pan positions the switch cycles through. A real 2SID rig places its
/// chips in the room, and that placement is half the reason to want a
/// second one before you are even out of voices.
const PAN_STOPS = [_]i8{ -100, -50, 0, 50, 100 };

/// Four ASCII columns — putStr is byte-wise, so no box-drawing dots
/// here. The NUMBER is the label: "L100", "L 50", "  C ", "R 50", and
/// every ±5 nudge in between reads exactly.
pub fn panLabel(pan: i8, buf: *[5]u8) []const u8 {
    if (pan == 0) return "  C ";
    const mag: u16 = @abs(@as(i16, pan));
    return std.fmt.bufPrint(buf, "{c}{d: >3}", .{
        @as(u8, if (pan < 0) 'L' else 'R'), mag,
    }) catch "  ? ";
}

/// The next pan stop (ENTER cycles, and SHIFT+Up jumps a whole stop).
pub fn nextPan(pan: i8) i8 {
    for (PAN_STOPS) |s| {
        if (pan < s) return s;
    }
    return PAN_STOPS[0];
}

/// The stop BELOW this one — SHIFT+Down's answer, and the reason the
/// switch stopped being a one-way street (s59). Walking off the left
/// edge wraps to hard right, exactly as `nextPan` wraps off the right.
pub fn prevPan(pan: i8) i8 {
    var i: usize = PAN_STOPS.len;
    while (i > 0) {
        i -= 1;
        if (pan > PAN_STOPS[i]) return PAN_STOPS[i];
    }
    return PAN_STOPS[PAN_STOPS.len - 1];
}

/// THE COLOUR SCHEMES' switch (s166), right-aligned on the song's first
/// row (the SOUNDS row, s170 — m64 moved it off the export row) the way
/// QUALITY sits on the SIDS header. It SHRINKS before it goes — the
/// word first, then nothing — so at the 80-column floor it never
/// writes over the SOUNDS button to its left (`from` is where that one
/// ends). The value is padded to the longest name, so the cell does not
/// reflow as it walks.
fn drawScheme(c: *TextCanvas, y: usize, from: usize, focused: bool) void {
    comptime var widest: usize = 0;
    inline for (theme.SCHEMES) |sc| widest = @max(widest, sc.name.len);
    var pad: [widest]u8 = @splat(' ');
    const name = theme.SCHEMES[theme.active].name;
    @memcpy(pad[0..name.len], name);
    const sw = widest + 4; // the drawn `[ SID-WIZARD ]`
    const right = c.w -| 1;
    if (right < from + sw) return;
    if (right >= from + sw + 8)
        c.putStr(right - sw - 8, y, "COLOURS", theme.chan_hdr, theme.bg);
    widgets.button(c, right - sw, y, &pad, focused);
}

/// SID-Wizard's per-chip-count caps, from settings.cfg — the numbers
/// that shrink under you when you switch a second chip on, which is
/// exactly why they are printed on the line where you switched it.
pub fn swInstCap(chips: usize) usize {
    return switch (chips) {
        0, 1 => 36,
        2 => 29,
        3 => 26,
        else => 22,
    };
}

/// The export target a rig of this size writes: the SWM magic's fourth
/// byte is 1/S/T/Q and the extension follows it. All four are written
/// (session 18), so the hint line names the real file the EXPORT verb
/// will produce.
pub fn swExt(chips: usize) []const u8 {
    return swmod.extForChips(chips);
}

/// X.7 — WHICH OF THE FOUR NAMES THIS SESSION'S SID HALF WEARS. The
/// view's twin of main's `sessSwmExt`, and the same sentence: a module
/// names its own chips, a duet's rig names them for the exporter. Every
/// line that used to hardcode `.swm` asks this instead — a `[SWM]`
/// session holding a `.sws` must not promise a file it will not write.
pub fn sessSwExt(st: *const hud.State) []const u8 {
    if (st.swm) |sm| return swExt(sm.chips());
    return swExt(@max(st.rig.activeCount(), 1));
}

fn focusedWid(st: *const hud.State) ?Wid {
    if (st.proj_form.widgets.len == 0) return null;
    return @enumFromInt(st.proj_form.focused().id);
}

/// THE SIDS TABLE. Four rows, always — the cap is SID-Wizard's own, and
/// showing it beats making the user discover it. A row is a chip: its
/// MODEL switch (off > 8580 > 6581 > off) and its PAN switch, then what
/// it owns — its columns when live, its parked cell count when not.
/// Parking never destroys, so switching a chip off needs no warning: the
/// count IS the reassurance.
///
/// Both switches are VALUES (s59): SHIFT+Left/Right steps them either
/// way — the model ring in both directions, the pan by 5 — and ENTER
/// keeps its one-way walk. A switch you can only push forwards is the
/// one control on the page that does not answer to the LSDJ hand.
///
/// The last line does the arithmetic an ear (and an exporter) asks for.
/// Switching a second chip on silently drops the instrument cap from 36
/// to 29 and changes the export target from .swm to .sws — if the
/// cockpit doesn't say so on the line where you flicked the switch, you
/// find out from a refusal three weeks later.
fn drawSids(c: *TextCanvas, st: *const hud.State, buf: []u8, y0: usize, syn_n: usize, dusk_n_rows: usize) void {
    const fw = focusedWid(st);
    // X.3 — WHO OWNS THE COUNT (s58). A SW module names its own chips,
    // so in [SWM] and [CO] the rows are the FILE's: no on/off switch (a
    // chip the module needs cannot be parked, and arming a fifth would
    // be the either/or violation), the last column names the SW TRACKS
    // the chip plays instead of the pattern columns it owns, and MODEL
    // and PAN stay live because what a chip SOUNDS like was never the
    // file's to say — SW's own `sid_id` bytes are C64 ADDRESS selectors.
    const owned = fileOwnedChips(st);
    c.putStr(X, y0, "SIDS", theme.sid_hdr, theme.bg);
    c.putStr(VAL_X + 1, y0, "MODEL", theme.chan_hdr, theme.bg);
    c.putStr(VAL_X + 12, y0, "PAN", theme.chan_hdr, theme.bg);
    c.putStr(VAL_X + 22, y0, if (owned != null) "VOICES" else "COLUMNS", theme.chan_hdr, theme.bg);
    // the rig's repair verb lives IN the rig's section, on the header
    // row's right edge — and inside the 80-col floor, which the old
    // numbers-row seat was not (s40). A file-owned chip is never "away":
    // it has no columns to be away FROM.
    const away = owned == null and rigIsAway(&st.rig);
    if (away)
        widgets.button(c, c.w -| 18, y0, "MOVE SIDS HOME", fw == .home_rig);
    // THE SAMPLING SWITCH (s64) shares this row, right-aligned, and to
    // the LEFT of that button when both are up. It SHRINKS before it
    // goes: at the 80-column floor with MOVE SIDS HOME showing there is
    // room for the switch but not for its word, and a switch you can
    // still reach beats a label you can read. The values are padded to
    // RESAMPLE's width for the same reason — a cell that reflowed as it
    // walked would push itself off the edge at exactly the width that
    // cannot afford it.
    const qlab = st.rig.quality.label();
    const qright = if (away) (c.w -| 18) -| 1 else c.w -| 1;
    const qsw = qlab.len + 4; // the drawn `[ RESAMPLE ]`
    const qmin = VAL_X + 30; // clear of the COLUMNS/VOICES header
    if (qright >= qmin + qsw + 8) {
        c.putStr(qright - qsw - 8, y0, "QUALITY", theme.chan_hdr, theme.bg);
        widgets.button(c, qright - qsw, y0, qlab, fw == .quality);
    } else if (qright >= qmin + qsw) {
        widgets.button(c, qright - qsw, y0, qlab, fw == .quality);
    }

    var lbuf: [5]u8 = undefined;
    var pbuf: [5]u8 = undefined;
    for (st.rig.chips, 0..) |chip, i| {
        if (owned) |n| if (i >= n) break; // the file says how many
        const y = y0 + 1 + i;
        const nbuf = std.fmt.bufPrint(buf, "{d}", .{i + 1}) catch "?";
        c.putStr(X + 2, y, nbuf, theme.text_dim, theme.bg);
        widgets.button(c, VAL_X, y, if (chip.model) |m| m.name() else "off ", fw == chipWid(i));
        if (owned != null) {
            widgets.button(c, VAL_X + 11, y, panLabel(chip.pan, &pbuf), fw == panWid(i));
            const s = std.fmt.bufPrint(buf, "SW tracks {d}-{d}", .{
                i * sidrig.VOICES + 1, (i + 1) * sidrig.VOICES,
            }) catch "";
            c.putStr(VAL_X + 22, y, s, theme.sid_hdr, theme.bg);
        } else if (chip.model != null) {
            widgets.button(c, VAL_X + 11, y, panLabel(chip.pan, &pbuf), fw == panWid(i));
            var pos: usize = 0;
            var cbuf: [40]u8 = undefined;
            for (chip.chans) |ch| {
                if (ch >= sidrig.MAX_CHANNELS) continue;
                const seg = std.fmt.bufPrint(cbuf[pos..], "{s}{s}", .{
                    if (pos == 0) "" else " ", st.rig.label(ch, &lbuf),
                }) catch break;
                pos += seg.len;
            }
            c.putStr(VAL_X + 22, y, cbuf[0..pos], theme.sid_hdr, theme.bg);
        } else {
            // a PARKED chip: say what is still sitting in its columns,
            // because that is the only place the bytes are visible
            const parked = parkedCells(st, chip.chans);
            if (parked > 0) {
                const s = std.fmt.bufPrint(buf, "-- {d} cells parked, switch on to get them back --", .{parked}) catch "";
                c.putStr(VAL_X + 11, y, s, theme.text_dim, theme.bg);
            } else {
                c.putStr(VAL_X + 11, y, "--", theme.dots, theme.bg);
            }
        }
    }

    // ---- DUST's four slots (XIII), under the chips ------------------
    // A SYN slot is a WHOLE reSID instance driven from software, so it
    // is rig inventory and it lives in the rig's own table. One switch
    // per row: the type column is fixed text until a second engine
    // exists, and the last column says the same thing a chip's does —
    // which pattern column the slot owns.
    if (syn_n > 0) {
        // ONE ROW, FOUR SWITCHES. A slot has exactly one fact of its
        // own to switch (armed or parked — the SOUND is in the patch,
        // the MIX is on the strip), and four rows of one switch each
        // would cost the 80x24 floor its FILES chapter. The cap is
        // still visible without hunting for it, which is why the
        // parked ones are drawn at all.
        const y = y0 + 1 + sidrig.MAX_SIDS;
        c.putStr(X, y, "DUST", theme.sid_hdr, theme.bg);
        var sbuf: [8]u8 = undefined;
        for (0..sidrig.MAX_DUST) |i| {
            const x = VAL_X + i * SLOT_W;
            const on = st.rig.dust[i].on;
            // the s93 rename: the tracks wear the synth's own name
            c.putStr(x, y, std.fmt.bufPrint(&sbuf, "DUST{d}", .{i + 1}) catch "DUST?", if (on) theme.chan_hdr else theme.text_dim, theme.bg);
            // XV — THE SAME CELL, THE SAME RING as a SID chip four rows
            // up: the model is the SLOT's fact, so arming a slot and
            // choosing its chip is one gesture and one width (both
            // labels are four columns, so nothing on this grid moved).
            widgets.button(
                c,
                x + 6,
                y,
                if (on) st.rig.dust[i].model.name() else "off ",
                fw == synWid(i),
            );
        }
    }
    if (dusk_n_rows > 0) {
        // XIV — DUSK's eight. TWO ROWS OF FOUR since s108 (m64's ask),
        // on the DUST row's own grid: eight cells to a line had to
        // shrink the name off every one of them, leaving a strip of
        // switches you had to COUNT along to know which slot you were
        // arming. Four to a row is the same cell the block above uses,
        // so the two synths read as one table with one column rhythm.
        const y = y0 + 1 + sidrig.MAX_SIDS + syn_n;
        c.putStr(X, y, "DUSK", theme.sid_hdr, theme.bg);
        var dbuf2: [8]u8 = undefined;
        if (dusk_n_rows >= 2) {
            for (0..sidrig.MAX_DUSK) |i| {
                const x = VAL_X + (i % SLOTS_PER_ROW) * SLOT_W;
                const ry = y + i / SLOTS_PER_ROW;
                const on = st.rig.dusk[i].on;
                c.putStr(x, ry, std.fmt.bufPrint(&dbuf2, "DUSK{d}", .{i + 1}) catch "DUSK?", if (on) theme.chan_hdr else theme.text_dim, theme.bg);
                widgets.button(c, x + 6, ry, if (on) "ON  " else "off ", fw == duskWid(i));
            }
        } else {
            // THE TIGHT RUNG: one line of compact cells (a digit and a
            // switch each), which is the row DUSK shipped with. The
            // label at the head of the line carries the name here, and
            // the digit says which slot.
            for (0..sidrig.MAX_DUSK) |i| {
                const x = VAL_X + i * 8;
                const on = st.rig.dusk[i].on;
                c.putStr(x, y, std.fmt.bufPrint(&dbuf2, "{d}", .{i + 1}) catch "?", if (on) theme.chan_hdr else theme.text_dim, theme.bg);
                widgets.button(c, x + 1, y, if (on) "ON " else "off", fw == duskWid(i));
            }
        }
    }

    // the arithmetic line, sized to survive the 80-column floor whole —
    // the last fact used to fall off the edge there (s40)
    const n = st.rig.activeCount();
    const dust_n0 = st.rig.dustCount();
    if (owned) |cn| {
        // the file-owned sentence answers the questions THIS shape has:
        // how many chips, where they came from, and what the other half
        // is doing — never "switch a chip on", which is the one move
        // that would break the session
        const src = if (st.swm_path) |p| std.fs.path.basename(p) else "this tune";
        const s = if (st.module != null)
            std.fmt.bufPrint(buf, "{d} SID{s} from {s}" ++ DOT ++ "the module brings the chips" ++
                DOT ++ "{d} PCM columns, no SID columns", .{
                cn, plural(cn), src, st.rig.it_channels,
            }) catch ""
        else
            std.fmt.bufPrint(buf, "{d} SID{s} from {s}" ++ DOT ++ "{d} SW tracks, ins cap {d}" ++
                DOT ++ "MODEL and PAN are DUET's own, saved in the .zon", .{
                cn, plural(cn), src, cn * sidrig.VOICES, swInstCap(cn),
            }) catch "";
        putJoined(c, X + 2, y0 + cn + 1, s, theme.text_dim);
        return;
    }
    const s = if (n == 0 and dust_n0 > 0)
        // a session with a SYN slot HAS a SID — just not a
        // SID-Wizard one, which is what this row is a list of
        std.fmt.bufPrint(buf, "{d} PCM columns" ++ DOT ++ "no SID-Wizard chip" ++ DOT ++
            "switch one on for three more voices", .{st.rig.it_channels}) catch ""
    else if (n == 0)
        std.fmt.bufPrint(buf, "{d} PCM columns, no SID half" ++ DOT ++
            "switch a chip on to get three voices", .{st.rig.it_channels}) catch ""
    else if (n == 1)
        std.fmt.bufPrint(buf, "{d} PCM + {d} SID cols" ++ DOT ++ "1SID exports .it + .swm" ++
            DOT ++ "ins cap {d}" ++ DOT ++ "IT cap {d}", .{
            st.rig.it_channels, st.rig.sdChanCount(), swInstCap(n), st.rig.itCap(),
        }) catch ""
    else
        std.fmt.bufPrint(buf, "{d} PCM + {d} SID cols" ++ DOT ++ "{d}SID exports .it + {s}" ++
            DOT ++ "ins cap {d}" ++ DOT ++ "IT cap {d}", .{
            st.rig.it_channels,  st.rig.sdChanCount(), n,
            swExt(n),            swInstCap(n),         st.rig.itCap(),
        }) catch "";
    // ... and the DUST sentence only when the ladder KEPT its row: at a
    // height that dropped it, these two lines would land on the FILES
    // chapter below
    const dust_n = if (syn_n >= 2) dust_n0 else 0;
    if (dust_n > 0) {
        // the DUST half gets its own sentence when it exists, because
        // the chips' arithmetic line has no room left and because what
        // a slot IS deserves saying once: a whole SID for one voice.
        // ITS OWN BUFFER: `s` above is a slice INTO `buf`, so
        // formatting over it here would print this line twice.
        var dbuf: [160]u8 = undefined;
        // sized to survive the 80-column floor WHOLE (the arithmetic
        // line's own rule, s40): the cap is the price a slot charges,
        // so it is the fact that earns the last words
        const ds = std.fmt.bufPrint(&dbuf, "{d} DUST column{s}" ++ DOT ++
            "a whole SID each, driven by software" ++ DOT ++ "IT cap {d}", .{
            dust_n, plural(dust_n), st.rig.itCap(),
        }) catch "";
        putJoined(c, X + 2, y0 + 2 + sidrig.MAX_SIDS, ds, theme.text_dim);
    }
    // XIV — DUSK's own sentence, when its ladder kept the row: under
    // BOTH switch rows since s108, which is the only rung that has it
    if (dusk_n_rows >= 3 and st.rig.duskCount() > 0) {
        var kbuf: [160]u8 = undefined;
        const kn = st.rig.duskCount();
        const ks = std.fmt.bufPrint(&kbuf, "{d} DUSK column{s}" ++ DOT ++
            "IT's samples as morphing wavetables" ++ DOT ++ "IT cap {d}", .{
            kn, plural(kn), st.rig.itCap(),
        }) catch "";
        putJoined(c, X + 2, y0 + 1 + sidrig.MAX_SIDS + syn_n + 2, ks, theme.text_dim);
    }
    putJoined(c, X + 2, y0 + 1 + sidrig.MAX_SIDS + syn_n + dusk_n_rows, s, theme.text_dim);
}

/// Non-empty cells sitting in a parked chip's columns.
fn parkedCells(st: *const hud.State, chans: [sidrig.VOICES]u8) usize {
    const m = st.module orelse return 0;
    var n: usize = 0;
    for (m.patterns) |*pat| {
        if (!pat.live()) continue; // M27: the shared silence holds nothing
        for (chans) |ch| {
            if (ch >= sidrig.MAX_CHANNELS) continue;
            var row: usize = 0;
            while (row < pat.rows) : (row += 1) {
                if (!pat.at(row, ch).isEmpty()) n += 1;
            }
        }
    }
    return n;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const h = c.h;
    var buf: [160]u8 = undefined;

    hud.drawHeader(c, st);

    const m = st.module orelse {
        // SWM-only session: the module's OWN song block (s79), then the
        // cockpit's three activity rows — NEW SWM starts another tune
        // from scratch (IV.3)
        const fw = focusedWid(st);
        const L = layoutFor(st, h);
        drawSwmSong(c, st, &buf, L, fw);
        widgets.button(c, VAL_X, L.verbs, "OPEN", fw == .open);
        widgets.button(c, VAL_X + 9, L.verbs, "NEW", fw == .new);
        widgets.button(c, VAL_X + 18, L.verbs, "NEW IT", fw == .new_it);
        widgets.button(c, VAL_X + 30, L.verbs, "NEW SWM...", fw == .new_swm);
        widgets.button(c, VAL_X + 45, L.verbs, coplayLabel(st), fw == .coplay);
        widgets.button(c, VAL_X, L.verbs + 1, "SAVE", fw == .save);
        widgets.button(c, VAL_X + 9, L.verbs + 1, "SAVE AS", fw == .save_as);
        widgets.button(c, VAL_X, L.verbs + 2, "EXPORT WAV", fw == .export_wav);
        c.putStr(X, L.prose, "SWM session - this module brings its own chips; there is no IT song to edit.", theme.text, theme.bg);
        putJoined(c, X, L.prose + 1, std.fmt.bufPrint(&buf, "SAVE writes the {s}" ++ DOT ++
            "SAVE AS picks a new file" ++ DOT ++ "NEW starts over.", .{sessSwExt(st)}) catch
            "SAVE writes the module" ++ DOT ++ "SAVE AS picks a new file" ++ DOT ++ "NEW starts over.", theme.text_dim);
        // X.3: the SETUP table, in this shape too — the whole-rig MODEL
        // button it replaces could only say ONE thing for every chip,
        // which is the wrong answer the moment a .sws is open (real
        // multi-SID rigs mix a 6581 with an 8580 on purpose)
        sectionRule(c, L.setup_rule, " SETUP ");
        drawSids(c, st, &buf, L.sids, synRowsFor(st, h), duskRowsFor(st, h));
        sectionRule(c, L.files_rule, " FILES ");
        drawSwmInfo(c, st, &buf, L.files);
        // the PROJECT row sits in FILES here too (s60) — it names the
        // session, which is what that chapter is a list of
        drawProject(c, st, L.files + 1);
        drawFieldHint(c, st, &buf);
        footer(c, st);
        return;
    };

    const fw = focusedWid(st);
    const editing = st.proj_form.editing;

    // ONE BREATH BETWEEN CHAPTERS (m64, s40) — and since s60 one under
    // the rule as well, plus the SONG rule that makes the top block a
    // chapter like the other two. Which of those the page can afford is
    // the layout's business, not the drawing's.
    // ... and the SIDS table is as tall as the rows it will DRAW: a duet
    // shows all four (the cap is the point), a co-play only the chips
    // its module owns, and FILES follows either without a hole under it
    const L = layoutFor(st, h);
    const fy = L.files; // first FILES row

    // ---- the song's own fields ----------------------------------------
    if (L.song_rule) |ry| sectionRule(c, ry, " SONG ");
    c.putStr(X, L.name, "NAME", theme.chan_hdr, theme.bg);
    const name_val = if (editing and fw == .name) st.proj_form.editText() else m.name;
    widgets.valueChip(c, VAL_X, L.name, NAME_W, name_val, fw == .name, editing and fw == .name);
    // THE SOUNDS SWITCH (I.2d): the value is the word the rack uses —
    // the ins column names P## raw, or I## with the map in front
    c.putStr(VAL_X + 28, L.name, "SOUNDS", theme.chan_hdr, theme.bg);
    const sounds = if (m.flags.instruments) "INSTRUMENTS" else "SAMPLES";
    widgets.button(c, VAL_X + 35, L.name, sounds, fw == .ins_mode);
    drawScheme(c, L.name, VAL_X + 35 + sounds.len + 5, fw == .scheme);

    c.putStr(X, L.author, "AUTHOR", theme.chan_hdr, theme.bg);
    const author_val = if (editing and fw == .author) st.proj_form.editText() else st.author;
    widgets.valueChip(c, VAL_X, L.author, NAME_W, author_val, fw == .author, editing and fw == .author);
    // THE SONG LEVEL (XIX): IT's GLOBAL and MIXING volume, under the
    // SOUNDS column — the song's two level knobs, every family's now.
    // MIX VOL's chip sits over P-HOP's (s170: the two labels end on
    // one column), so it stays put when the SOUNDS column moves

    c.putStr(VAL_X + 28, L.author, "GLOBAL VOL", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 39, L.author, st, .gv, m.global_vol);
    c.putStr(VAL_X + 47, L.author, "MIX VOL", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 55, L.author, st, .mv, m.mix_vol);

    // the song's numbers, on one even rhythm (label, chip, two-cell gap).
    // They sit with the fields since s60 — they ARE fields, and the verb
    // rows used to cut them off from the two above them.
    c.putStr(X, L.nums, "SPEED", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X, L.nums, st, .speed, m.speed);
    c.putStr(VAL_X + 6, L.nums, "TEMPO", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 12, L.nums, st, .tempo, m.tempo);
    // how many PCM columns the grid shows. Lowering it PARKS the rest —
    // their bytes stay, which is why the number is safe to fiddle with
    // (the label is four wider than the "IT COLS" it replaced — m64
    // named it IT CHANNELS, and the row still lands inside 80)
    c.putStr(VAL_X + 18, L.nums, "IT CHANNELS", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 30, L.nums, st, .it_chans, st.rig.it_channels);
    // and how far one Ctrl+Left/Right travels across them
    c.putStr(VAL_X + 36, L.nums, "CH-HOP", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 43, L.nums, st, .chan_hop, st.chan_hop);
    c.putStr(VAL_X + 49, L.nums, "P-HOP", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 55, L.nums, st, .pat_hop, st.pat_hop);

    // THE THREE ACTIVITY ROWS (m64's session-37 ruling): open+new,
    // save, export — each conditional button on its activity's line
    widgets.button(c, VAL_X, L.verbs, "OPEN", fw == .open);
    widgets.button(c, VAL_X + 9, L.verbs, "NEW", fw == .new);
    widgets.button(c, VAL_X + 18, L.verbs, "NEW IT", fw == .new_it);
    widgets.button(c, VAL_X + 30, L.verbs, "NEW SWM...", fw == .new_swm);
    widgets.button(c, VAL_X + 45, L.verbs, coplayLabel(st), fw == .coplay);
    widgets.button(c, VAL_X, L.verbs + 1, "SAVE", fw == .save);
    widgets.button(c, VAL_X + 9, L.verbs + 1, "SAVE AS", fw == .save_as);
    if (st.swm != null)
        widgets.button(c, VAL_X + 30, L.verbs + 1, "SAVE SWM AS", fw == .save_swm_as);
    widgets.button(c, VAL_X, L.verbs + 2, "EXPORT WAV", fw == .export_wav);
    if (st.sidChanCount() > 0) {
        // says what it DOES: the SD columns become a real module, and
        // the label names the file the RIG will produce
        var swmb: [32]u8 = undefined;
        widgets.button(c, VAL_X + 18, L.verbs + 2, swmButtonLabel(st, &swmb), fw == .export_swm);
    }

    sectionRule(c, L.setup_rule, " SETUP ");
    drawSids(c, st, &buf, L.sids, synRowsFor(st, h), duskRowsFor(st, h));

    sectionRule(c, L.files_rule, " FILES ");

    // ---- the files ----------------------------------------------------
    c.putStr(X, fy, "IT SONG", theme.ins_col, theme.bg);
    if (st.module_path) |p| {
        line(c, VAL_X, fy, &buf, "{s}{s}", .{ base(p), if (st.dirty) " *" else "" });
    } else {
        line(c, VAL_X, fy, &buf, "(unsaved{s} - SAVE writes .zon + .it)", .{if (st.dirty) " *" else ""});
    }
    // the counts sit on the right edge — the same column every FILES
    // row's tail speaks, and the 80-col floor keeps them whole
    countsLine(c, fy, &buf, "{d} pattern{s}" ++ DOT ++ "{d} sample{s}" ++ DOT ++ "{d} instrument{s}", .{
        m.patternCount(),    plural(m.patternCount()),
        m.sampleCount(),     plural(m.sampleCount()),
        m.instrumentCount(), plural(m.instrumentCount()),
    });

    // XVII.A3 — THE SWI POOL ROW IS GONE. It listed the `.swi` files a
    // project referenced, and a project references none: the
    // instruments live inside it now. What it was really counting moved
    // onto the PROJECT line below, beside the chords and the two synth
    // banks — which is also where the truncation it did silently at
    // `fbuf: [96]u8` stops mattering, because a count cannot overflow.

    // ... the module's own row ONLY when there is a module (s108): a
    // duet used to hold this line blank, and a blank line INSIDE a
    // chapter reads as a hole in the list rather than as air. Closing
    // it is what pays for DUSK's second switch row at the same height.
    if (st.swm != null) {
        drawSwmInfo(c, st, &buf, fy + 1);
        drawProject(c, st, fy + 2);
    } else {
        drawProject(c, st, fy + 1);
    }

    drawFieldHint(c, st, &buf);
    footer(c, st);
}

/// The PROJECT row: the `.zon` this session is, or the fact that it is
/// not one yet. Both cockpit shapes draw it at the foot of FILES.
fn drawProject(c: *TextCanvas, st: *const hud.State, y: usize) void {
    c.putStr(X, y, "PROJECT", theme.chan_hdr, theme.bg);
    if (st.project) |name| {
        c.putStr(VAL_X, y, if (name.len > 0) name else "(unnamed)", theme.text_bright, theme.bg);
    } else {
        c.putStr(VAL_X, y, "(unsaved session)", theme.text_dim, theme.bg);
    }
    drawProjectCounts(c, st, y);
}

/// XVII.A3 — WHAT THE PROJECT HOLDS THAT IS NOT A FILE, on the row that
/// names it. The IT SONG line has carried its own counts since s60; the
/// four things the `.zon` keeps INSIDE itself had no line at all, and
/// the SWI POOL row above was standing in for one quarter of it by
/// listing filenames.
///
/// Empty categories are left out rather than printed as `0` — a fresh
/// duet says nothing here, and a count only appears once there is
/// something to count (the omit-when-virgin rule the writer follows).
/// The S## count is the CONTENT, not the address space (VIII.3b).
fn drawProjectCounts(c: *TextCanvas, st: *const hud.State, y: usize) void {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    const H = struct {
        fn put(b: []u8, at: *usize, count: usize, comptime unit: []const u8) void {
            if (count == 0) return;
            const s = std.fmt.bufPrint(b[at.*..], "{s}{d} " ++ unit, .{
                if (at.* == 0) "" else DOT, count,
            }) catch return;
            at.* += s.len;
        }
    };
    H.put(&buf, &n, chordedit.count(st.chords_view), "chords");
    H.put(&buf, &n, st.poolUsed(), "S##");
    H.put(&buf, &n, st.dustUsed(), "D##");
    H.put(&buf, &n, st.duskUsed(), "K##");
    if (n == 0) return;
    var line_buf: [64]u8 = undefined;
    countsLine(c, y, &line_buf, "{s}", .{buf[0..n]});
}

/// The cockpit's hint on the HOUSE line (s39, m64's ask): what the
/// focused field means, on the LAST row above the separator — the
/// ▸ line every editor page speaks, not a caption floating under
/// the buttons. The two NUMBERS up there change what the pattern
/// page does, and neither says so from four characters of label
/// (m64's rule — the screen explains itself, not the help page).
fn drawFieldHint(c: *TextCanvas, st: *const hud.State, buf: []u8) void {
    const hint = fieldHint(st, buf) orelse return;
    c.put(X, c.h - 2, 0x25B8, theme.accent_pink, theme.bg); // ▸
    c.putStr(X + 2, c.h - 2, hint[0..@min(hint.len, c.w -| (X + 2))], theme.text, theme.bg);
}

/// XIII — the ARM switch's own line: what a DUST slot is, which
/// column it takes, and (while it is off) what it will cost.
///
/// XV — and which CHIP it plays on, because the switch chooses that too
/// now. An armed slot's line names the model and says it is the SLOT's,
/// since the D## patch page no longer has a chip cell to look for.
fn synHint(st: *const hud.State, buf: []u8) []const u8 {
    const i = widSyn(@intFromEnum(focusedWid(st) orelse return "")) orelse return "";
    if (st.rig.dust[i].on) {
        return std.fmt.bufPrint(buf, "DUST{d}: MOS {s}, the SLOT's chip, playing " ++
            "patch D{X:0>2} on CH{d} - SHIFT+Left/Right walks off > 8580 > 6581", .{
            i + 1,
            st.rig.dust[i].model.name(),
            @as(usize, st.rig.dust[i].patch) + 1,
            sidrig.DUST_BASE + i + 1,
        }) catch "DUST's own column";
    }
    return std.fmt.bufPrint(buf, "DUST{d}: arm DUST here and pick its chip - one " ++
        "whole SID for one voice, on CH{d}; the IT side then caps at {d}", .{
        i + 1, sidrig.DUST_BASE + i + 1, sidrig.IT_CAP_DUST,
    }) catch "arm a DUST slot";
}

/// XIV — the DUSK switches' hint, the SYN one's shape.
fn duskHint(st: *const hud.State, buf: []u8) []const u8 {
    const i = widDusk(@intFromEnum(focusedWid(st) orelse return "")) orelse return "";
    if (st.rig.dusk[i].on) {
        return std.fmt.bufPrint(buf, "DUSK{d}: a morphing wavetable synth, " ++
            "playing patch K{X:0>2} on CH{d} - off parks the column, keeps the notes", .{
            i + 1, @as(usize, st.rig.dusk[i].patch) + 1, sidrig.DUSK_BASE + i + 1,
        }) catch "DUSK's own column";
    }
    return std.fmt.bufPrint(buf, "DUSK{d}: arm the wavetable synth here - it plays " ++
        "the sample bank, on CH{d}; the IT side then caps at {d}", .{
        i + 1, sidrig.DUSK_BASE + i + 1, sidrig.IT_CAP_DUSK,
    }) catch "arm a DUSK slot";
}

/// Does this session HAVE a SID half — armed chips of its own, or a
/// loaded module? Several hints describe what the SID side does with a
/// number, and in `[IT]` there is no SID side to describe.
fn hasSidHalf(st: *const hud.State) bool {
    return st.swm != null or st.rig.activeCount() > 0;
}

/// What the focused field MEANS, in one line. Only the fields whose
/// four-character label cannot carry it — the rest say it themselves.
fn fieldHint(st: *const hud.State, buf: []u8) ?[]const u8 {
    var dbb: [8]u8 = undefined; // XIX: the level hints' dB text
    return switch (focusedWid(st) orelse return null) {
        .open => "OPEN: a project, song, module, instrument or sample - 'o' here, F9 anywhere",
        .export_wav => "EXPORT WAV: render the song to a .wav - length, fade and stems next (^E)",
        .new => "NEW: a fresh untitled DUET - PCM channels + a SID chip, saves as .zon project",
        .new_it => "NEW IT: a fresh Impulse Tracker song - pure PCM, no chips, SAVE writes the .it",
        .new_swm => "NEW SW TUNE: pick .swm/.sws/.swt/.swq - 1-4 SIDs, 3-12 tracks, W01 saw-solo",
        // XIII: what a SYN slot IS, in the one line the switch has —
        // and it names the price, because arming one takes four IT
        // columns away and that must never be a surprise
        .syn0, .syn1, .syn2, .syn3 => synHint(st, buf),
        .dusk0, .dusk1, .dusk2, .dusk3, .dusk4, .dusk5, .dusk6, .dusk7 => duskHint(st, buf),
        // THE MODULE'S OWN FIELDS (s79). SID-Wizard gives a tune ONE
        // 40-character line and a convention for using it, so both
        // halves say that out loud rather than pretending to be two.
        .sw_name => "NAME: the tune's title - it shares ONE 40-char line with AUTHOR (SW's)",
        .sw_author => "AUTHOR: goes before the title as AUTHOR:TITLE - SID-Wizard's convention",
        .sw_speed => "MULTISPEED: player calls per PAL frame, 1-8 - SID-Wizard's own cap",
        .sw_hilite => "HIGHLIGHT: the grid lifts every Nth row - a waltz LOOKS like a waltz",
        .sw_ptnlen => "PHRASE LEN: what a phrase is until 'l' on the grid resizes that one",
        .save => switch (st.fileMode()) {
            // the compatibility promise, said where SAVE fires (s42)
            .it => "SAVE writes the .it, and ONLY it - [IT] is a compatibility mode",
            .swm => std.fmt.bufPrint(buf, "SAVE writes the {s}, and ONLY it - " ++
                "[SWM] is a compatibility mode", .{sessSwExt(st)}) catch null,
            .zon, .co => "SAVE writes the .zon project and its .it song (and the .swm, if changed)",
        },
        .save_as => switch (st.fileMode()) {
            .it => "SAVE AS: a new .it file ([IT] saves nothing else)",
            .swm => std.fmt.bufPrint(buf, "SAVE AS: a new {s} file", .{sessSwExt(st)}) catch null,
            .zon, .co => "SAVE AS: a new .zon project (and the .it song beside it)",
        },
        .save_swm_as => std.fmt.bufPrint(buf, "SAVE SWM AS: write the SID module to its own new {s} file", .{
            sessSwExt(st),
        }) catch null,
        // X.5: OPEN replaces, so this is the road into (and out of)
        // co-play — and the line says which way it goes right now
        .coplay => if (st.module != null and st.swm != null)
            (if (st.coplay_guest_it)
                "DROP IT: release the PCM half - the module plays alone again"
            else
                "DROP SWM: release the SID module - a plain IT song again")
        else if (st.swm != null)
            "+ CO-PLAY: add an IT song beside this module - the IT song sets the tempo"
            // THE EITHER/OR LAW, SAID BEFORE THE PRESS (s62). A duet's
            // armed chips ARE its SID half, so this button REFUSES here —
            // and the hint promised the opposite, which is the same lie
            // F2 and F4 were telling one key over. A hint has to know
            // what its own button will do.
        else if (st.rig.activeCount() > 0)
            "+ CO-PLAY: this duet's chips ARE its SID half - switch them off below first"
        else
            "+ CO-PLAY: add a SID-Wizard module beside this song - OPEN alone REPLACES",
        // the chip rows say what THIS shape can do with them — and since
        // s59 they name the KEYS first, because the switches answer to
        // the same SHIFT+arrows every other value on the page does
        .chip0, .chip1, .chip2, .chip3 => if (fileOwnedChips(st) != null)
            "SHIFT+Left/Right flips this chip 6581 <-> 8580 (ENTER too) - the MODULE names the count"
        else
            "SHIFT+Left/Right walks off > 8580 > 6581 > off (ENTER too) - a chip ON gives 3 SID columns",
        // THE SAMPLING KNOB says the KEYS, then the TRADE — the two
        // things you cannot get from the three words on the switch
        .quality => std.fmt.bufPrint(
            buf,
            "SHIFT+Left/Right walks FAST > INTERP > RESAMPLE - {s}",
            .{st.rig.quality.blurb()},
        ) catch "QUALITY: how reSID makes 48 kHz from the chip's 1 MHz",
        .pan0, .pan1, .pan2, .pan3 => if (fileOwnedChips(st) != null)
            "SHIFT+Left/Right nudges 5, SHIFT+Up/Down jumps a stop - a .swm stores no pan, DUET does"
        else
            "SHIFT+Left/Right nudges 5, SHIFT+Up/Down jumps a stop - this chip's place in the stereo field",
        .export_swm => "the SID columns become a real SID-Wizard module - the number of SID chips picks the format",
        .scheme => std.fmt.bufPrint(
            buf,
            "{s} - SHIFT+Left/Right walks the schemes, kept for this machine",
            .{theme.SCHEMES[theme.active].blurb},
        ) catch "the screen's colours - kept on this machine, never in the song",
        // THE HONEST LINE (IX.3): the count is a DISPLAY cap — the player
        // has never read it — so a parked column with notes in it still
        // sounds while nothing on screen draws it. Say so, permanently,
        // on the page that owns the number; the nudge receipt scrolls
        // away and this does not.
        .it_chans => blk: {
            const m = st.module orelse
                break :blk "IT CHANNELS: PCM columns on the grid  -  ALT+UP/DOWN on the pattern page";
            const parked = m.channelsWithCells(st.rig.it_channels, sidrig.MAX_CHANNELS);
            break :blk if (parked > 0) std.fmt.bufPrint(
                buf,
                "IT CHANNELS: columns on the grid  -  {d} parked channel{s} above it STILL PLAY",
                .{ parked, @as([]const u8, if (parked == 1) "" else "s") },
            ) catch null else @as(
                ?[]const u8,
                "IT CHANNELS: PCM columns on the grid  -  nothing above it holds a note (ALT+UP/DOWN too)",
            );
        },
        .chan_hop => std.fmt.bufPrint(
            buf,
            "CH-HOP: Ctrl+Left/Right jumps {d} channel{s} in the pattern grid  -  saved with the project",
            .{ st.chan_hop, @as([]const u8, if (st.chan_hop == 1) "" else "s") },
        ) catch null,
        .pat_hop => std.fmt.bufPrint(
            buf,
            "P-HOP: Ctrl+'+'/Ctrl+'-' jumps {d} pattern{s} on the pattern page  -  ^G goes to one by number",
            .{ st.pat_hop, @as([]const u8, if (st.pat_hop == 1) "" else "s") },
        ) catch null,
        .home_rig => "MOVE SIDS HOME: put every SID voice on its fixed home CH53-CH64  -  " ++
            "cells travel, nothing is lost",
        .ins_mode => if (st.module) |m| @as(?[]const u8, if (m.flags.instruments)
            "SOUNDS: the ins column names I## (map, envelopes, NNA)  -  ENTER back to raw P##"
        else
            "SOUNDS: the ins column plays P## raw  -  ENTER switches to I## instruments") else null,
        // ... and these two only have a SID half to talk about when the
        // session HAS one: in [IT] they were describing a half that is
        // not there, which is m64's own complaint one page over
        .speed => if (hasSidHalf(st))
            "SPEED: ticks per row  -  the SID half plays at this speed too"
        else
            "SPEED: ticks per row  -  fewer ticks is a faster song",
        .tempo => if (hasSidHalf(st))
            "TEMPO: BPM  -  Axx/Txx in the pattern bend both halves while it plays"
        else
            "TEMPO: BPM  -  Axx/Txx in the pattern bend it while it plays",
        // XIX: the number says what it is relative to (s64's rule) —
        // 128 is unity for both, and the dB is of THIS value
        .gv => if (st.module) |m| std.fmt.bufPrint(
            buf,
            "GLOBAL VOL: the whole song's volume, 0-128  -  {d} = {s} dB, Vxx/Wxx in the pattern move it live",
            .{ m.global_vol, levelDb(m.global_vol, &dbb) },
        ) catch null else null,
        .mv => if (st.module) |m| std.fmt.bufPrint(
            buf,
            "MIX VOL: the whole song's level, 0-128  -  {d} = {s} dB, 48 is IT's default, 128 is unity",
            .{ m.mix_vol, levelDb(m.mix_vol, &dbb) },
        ) catch null else null,
        else => null,
    };
}

/// A song level (GV or MV, 0-128) as dB relative to 128 = unity, one
/// decimal, "-inf" at 0 — what the ▸ hint prints beside the number.
pub fn levelDb(v: u8, buf: []u8) []const u8 {
    if (v == 0) return "-inf";
    const db = 20.0 * @log10(@as(f32, @floatFromInt(v)) / 128.0);
    return std.fmt.bufPrint(buf, "{d:.1}", .{db}) catch "?";
}

fn numChip(c: *TextCanvas, x: usize, y: usize, st: *const hud.State, which: Wid, val: u8) void {
    const fw = focusedWid(st);
    var nbuf: [8]u8 = undefined;
    const entry = st.proj_form.numEntry();
    const is_focused = fw == which;
    const s = if (is_focused and entry.len > 0)
        entry
    else
        std.fmt.bufPrint(&nbuf, "{d}", .{val}) catch "?";
    widgets.valueChip(c, x, y, NUM_W, s, is_focused, is_focused and entry.len > 0);
}

/// **THE [SWM] SESSION'S SONG BLOCK** (s79). The same three rows the
/// duet page has, speaking the module's own facts: SID-Wizard's 40-char
/// info field as the two fields it means, its SUBTUNE count, and the
/// three header bytes it lets you set. It is the whole reason a `.swm`
/// stopped being the one document in DUET you could not name.
fn drawSwmSong(
    c: *TextCanvas,
    st: *const hud.State,
    buf: []u8,
    L: Layout,
    fw: ?Wid,
) void {
    const sm = st.swm orelse return;
    const editing = st.proj_form.editing;
    if (L.song_rule) |ry| sectionRule(c, ry, " SONG ");

    c.putStr(X, L.name, "NAME", theme.chan_hdr, theme.bg);
    const name_val = if (editing and fw == .sw_name)
        st.proj_form.editText()
    else
        swmod.infoTitle(&sm.header);
    widgets.valueChip(c, VAL_X, L.name, NAME_W, name_val, fw == .sw_name, editing and fw == .sw_name);

    // THE SUBTUNE COUNT rides the NAME row, where the duet shape keeps
    // its SOUNDS switch — a fact, not a knob: `[+ SUBTUNE]` on the song
    // screen is the verb, and a second road to it would be a second
    // implementation. It says the CAP too, because "3" alone does not
    // say whether there is room for another (m64's own rule).
    c.putStr(VAL_X + 28, L.name, "SUBTUNES", theme.chan_hdr, theme.bg);
    putJoined(c, VAL_X + 37, L.name, std.fmt.bufPrint(buf, "{d} of {d}", .{
        sm.subtuneCount(), sm.subtuneCap(),
    }) catch "", theme.text_bright);
    drawScheme(c, L.name, VAL_X + 37 + "999 of 999".len + 1, fw == .scheme);

    c.putStr(X, L.author, "AUTHOR", theme.chan_hdr, theme.bg);
    const auth_val = if (editing and fw == .sw_author)
        st.proj_form.editText()
    else
        swmod.infoAuthor(&sm.header);
    widgets.valueChip(c, VAL_X, L.author, NAME_W, auth_val, fw == .sw_author, editing and fw == .sw_author);

    // ... and the three header bytes SID-Wizard lets you set, on the
    // duet row's own rhythm (label, chip, two-cell gap).
    c.putStr(X, L.nums, "MULTISPEED", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 1, L.nums, st, .sw_speed, sm.header.fspeed);
    c.putStr(VAL_X + 7, L.nums, "HIGHLIGHT", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 17, L.nums, st, .sw_hilite, sm.header.highlight);
    c.putStr(VAL_X + 23, L.nums, "PHRASE LEN", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 34, L.nums, st, .sw_ptnlen, sm.header.default_pattern_len);
}

fn drawSwmInfo(c: *TextCanvas, st: *const hud.State, buf: []u8, y: usize) void {
    const sm = st.swm orelse return;
    c.putStr(X, y, "SWM", theme.sid_hdr, theme.bg);
    // ... AND IN A [SWM] SESSION THE TITLE IS NOT REPEATED HERE (s79):
    // it has an editable field of its own two chapters up now, and one
    // fact drawn twice is the shape M31 spent a session removing. The
    // co-play shape keeps it — there the SONG block is the IT song's,
    // and this row is the only place the module's own line appears.
    if (st.module == null) {
        const s = std.fmt.bufPrint(buf, "{d}x multispeed" ++ DOT ++ "{d} patterns" ++ DOT ++
            "{d} instruments (W##)" ++ DOT ++ "{d} SW tracks", .{
            sm.header.fspeed, sm.patternCount(), sm.instrumentCount(), sm.tracks(),
        }) catch return;
        putJoined(c, VAL_X, y, s[0..@min(s.len, c.w -| VAL_X -| 1)], theme.text);
        return;
    }
    // A MULTI-SID module names its chips and nothing else about them:
    // no model, no pan (its `sid_id` bytes are C64 ADDRESS selectors).
    // Both are DUET's since X.3 and live one section up in SETUP, so
    // this row points there instead of claiming CENTRE — which stopped
    // being true the moment the pans became editable and saveable.
    // Since s40 the note rides the SWM row itself: the old second line
    // collided with the PROJECT row below it.
    const room = c.w -| VAL_X -| 1;
    const s = if (sm.chips() > 1) blk: {
        // the full teaching when the row affords it, the bare fact when
        // a long author line leaves no room — never a cut-off word
        const full = std.fmt.bufPrint(buf, "\"{s}\"" ++ DOT ++ "{d}x multispeed" ++ DOT ++
            "{d} patterns" ++ DOT ++ "{d} W##" ++ DOT ++
            "{d} SIDs, set by the file - MODEL/PAN in SETUP", .{
            swmod.authorTrim(&sm.header), sm.header.fspeed,
            sm.patternCount(),            sm.instrumentCount(),
            sm.chips(),
        }) catch return;
        if (full.len <= room) break :blk full;
        break :blk std.fmt.bufPrint(buf, "\"{s}\"" ++ DOT ++ "{d}x multispeed" ++ DOT ++
            "{d} patterns" ++ DOT ++ "{d} W##" ++ DOT ++ "{d} SIDs (see SETUP)", .{
            swmod.authorTrim(&sm.header), sm.header.fspeed,
            sm.patternCount(),            sm.instrumentCount(),
            sm.chips(),
        }) catch return;
    } else std.fmt.bufPrint(buf, "\"{s}\"" ++ DOT ++ "{d}x multispeed" ++ DOT ++
        "{d} patterns" ++ DOT ++ "{d} instruments (W##)", .{
        swmod.authorTrim(&sm.header), sm.header.fspeed, sm.patternCount(), sm.instrumentCount(),
    }) catch return;
    putJoined(c, VAL_X, y, s[0..@min(s.len, room)], theme.text);
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag = "UP/DN focus   ENTER edit/run   digits type";
    _ = hud.drawFooterTag(c, tag, 1 + st.keyHint().len, tw);
}

/// The page's chapter line, at this page's own margins — the kit owns
/// the drawing (`widgets.sectionRule`), the song screen wanted the same
/// furniture the day after this page grew it.
fn sectionRule(c: *TextCanvas, y: usize, word: []const u8) void {
    widgets.sectionRule(c, X - 1, y, c.w -| (X - 1) -| 2, word);
}

const DOT = widgets.DOT;
const putJoined = widgets.putJoined;

/// "s" unless there is exactly one of them — a count row that says
/// "1 patterns" is the kind of thing a polish pass exists to remove.
fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// A FILES row's tail — the counts — on the page's right edge, dim.
/// One shared column for every row's metadata, whole at the 80 floor.
fn countsLine(
    c: *TextCanvas,
    y: usize,
    buf: []u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return;
    const x = @max(c.w -| s.len -| 2, VAL_X + 28);
    putJoined(c, x, y, s, theme.text_dim);
}

fn base(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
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

const tst = std.testing;

// The one thing a height-driven layout must never do: write over the
// ▸ hint line, the page rule or the footer. Every height from the
// 80x24 floor up, both shapes, every chip count — the ladder either
// finds a rhythm that fits or it degrades until one does.
test "layout: nothing ever reaches the hint line" {
    for ([_]Shape{ .duet, .swm }) |shape| {
        var chips: usize = 1;
        while (chips <= sidrig.MAX_SIDS) : (chips += 1) {
            var h: usize = 24;
            while (h <= 80) : (h += 1) {
                const l = layout(h, shape, chips);
                try tst.expect(l.last + BELOW <= h);
                // and the chapters stay in order, with the SIDS table
                // (header + chips + describe) clearing the FILES rule
                if (l.song_rule) |ry| try tst.expect(ry < l.name);
                try tst.expect(l.verbs + 2 < l.setup_rule);
                try tst.expect(l.setup_rule < l.sids);
                try tst.expect(l.sids + chips + 1 < l.files_rule);
                try tst.expect(l.files_rule < l.files);
                try tst.expect(l.files <= l.last);
                if (shape == .duet) {
                    try tst.expect(l.name < l.author);
                    try tst.expect(l.author < l.nums);
                    try tst.expect(l.nums < l.verbs);
                }
            }
        }
    }
}

// XIII — THE DUST RUNG. Two more rows at the bottom of SETUP (the four
// ARM switches, and the sentence that only exists while a slot is
// armed) on a page whose 80x24 layout had exactly zero slack. So they
// join the ladder: the sentence goes first, then the switch row, and at
// the floor the cockpit is the page it was before the synth existed.
test "layout: the DUST rows degrade, and the floor is the pre-DUST page" {
    var chips: usize = 1;
    while (chips <= sidrig.MAX_SIDS) : (chips += 1) {
        var syn: usize = 0;
        while (syn <= 2) : (syn += 1) {
            var h: usize = 24;
            while (h <= 80) : (h += 1) {
                const l = layoutRows(h, .duet, chips, syn);
                // the invariant that matters: with the rows the ladder
                // ACTUALLY resolved, nothing reaches the hint line
                if (l.last + BELOW <= h) {
                    try tst.expect(l.sids + chips + syn + 1 < l.files_rule);
                }
            }
        }
    }
    // AT THE FLOOR, ROW BY ROW — the ladder each shortening bought.
    // DUST shipped against a FOUR-row inventory, where 80x24 had room
    // for neither synth rung; s108 gave the duet three and bought
    // DUST's switch row; XVII.A3 gave it two (the SWI POOL line went)
    // and bought DUSK's row over it. XXVIII A5 took the two rules out of
    // the page and 80x24 now seats every rung a duet asks for — DUST's
    // switch row and DUSK's two with the three-row FILES chapter, DUST's
    // two over the co-play's four.
    const floor = layoutRows(24, .duet, sidrig.MAX_SIDS, 0);
    try tst.expectEqual(layout(24, .duet, sidrig.MAX_SIDS).last, floor.last);
    try tst.expect(layoutInv(24, .duet, sidrig.MAX_SIDS, 2, 4).last + BELOW <= 24);
    try tst.expect(layoutInv(24, .duet, sidrig.MAX_SIDS, 3, 4).last + BELOW > 24);
    try tst.expect(layoutInv(24, .duet, sidrig.MAX_SIDS, 3, 3).last + BELOW <= 24);
    try tst.expect(layoutInv(24, .duet, sidrig.MAX_SIDS, 4, 3).last + BELOW > 24);
    try tst.expect(layoutInv(24, .duet, sidrig.MAX_SIDS, 4, 2).last + BELOW <= 24);
    // a roomy terminal keeps both, and every row still clears FILES
    const roomy = layoutRows(40, .duet, sidrig.MAX_SIDS, 2);
    try tst.expect(roomy.last + BELOW <= 40);
    try tst.expect(roomy.sids + sidrig.MAX_SIDS + 2 + 1 < roomy.files_rule);
}

// s108 — THE COLLAPSED FILES ROW PAYS FOR DUSK'S SECOND SWITCH ROW.
// An unpaired session lists three files (IT SONG, SWI POOL, PROJECT),
// not four: the module's row was being held blank, which is a hole in a
// chapter, and giving it back is EXACTLY the row DUSK's two-row grid
// costs. So every height that showed both synths before still shows
// them — the page ends on the same line it always did.
test "layout: the collapsed FILES row buys DUSK's second switch row" {
    var syn: usize = 0;
    while (syn <= 2) : (syn += 1) {
        var h: usize = 24;
        while (h <= 80) : (h += 1) {
            // s107's page: one DUSK row, four FILES rows ...
            const before = layoutInv(h, .duet, sidrig.MAX_SIDS, syn + 1, 4);
            // ... and this one: two DUSK rows, three FILES rows
            const after = layoutInv(h, .duet, sidrig.MAX_SIDS, syn + 2, 3);
            try tst.expectEqual(before.last, after.last);
        }
    }
}

// XIV/s108 — THE DUSK RUNGS. Three of them now (both switch rows plus
// the armed sentence, both rows alone, one compact row of eight), and
// whichever the ladder resolves, the SETUP table's last line still
// clears the FILES rule and the chapter still ends on `last`.
test "layout: the DUSK rows degrade without ever reaching FILES" {
    var syn: usize = 0;
    while (syn <= 2) : (syn += 1) {
        var dusk: usize = 0;
        while (dusk <= 3) : (dusk += 1) {
            var h: usize = 24;
            while (h <= 80) : (h += 1) {
                const l = layoutInv(h, .duet, sidrig.MAX_SIDS, syn + dusk, 3);
                if (l.last + BELOW > h) continue; // below the floor: it clips
                // the SIDS header, the chips, both synth blocks and the
                // arithmetic line all land above the next chapter
                try tst.expect(l.sids + 1 + sidrig.MAX_SIDS + syn + dusk < l.files_rule);
                // ... and the three FILES rows end on the page's last
                try tst.expectEqual(l.files + 2, l.last);
            }
        }
    }
    // the [SWM] page lists two files, and says so
    const sw = layoutInv(40, .swm, 1, 0, invRows(.swm, true));
    try tst.expectEqual(sw.files + 1, sw.last);
}

// m64's s60 ruling: a modern terminal is 30+ rows, so the page is laid
// out RICH and degrades — the SONG rule first, then the blank BELOW
// each rule, then s40's blank above it. At the 80x24 floor the result
// is exactly the packed layout that shipped before this session.
test "layout: the rhythm degrades in m64's order" {
    const roomy = layout(40, .duet, sidrig.MAX_SIDS);
    try tst.expect(roomy.song_rule != null);
    try tst.expectEqual(@as(usize, 2), roomy.sids - roomy.setup_rule); // rule, blank, table
    try tst.expectEqual(@as(usize, 2), roomy.files - roomy.files_rule);

    // the SONG rule goes FIRST: the blank under a rule is what m64 asked
    // for, the extra chapter is this session's own idea. XXVIII A5 gave
    // the page two rows, so every rung arrives two rows earlier than it
    // did (the SONG rule stays down to 29, the air to 26).
    const mid = layout(28, .duet, sidrig.MAX_SIDS);
    try tst.expectEqual(@as(?usize, null), mid.song_rule);
    try tst.expectEqual(@as(usize, 2), mid.sids - mid.setup_rule);

    // ... then the air. XVII.A3 gave the FILES chapter a row back (the
    // SWI POOL line), so every rung below the top one now arrives ONE
    // ROW LATER: what needed h=28 to stay roomy needs h=28 still, and
    // the air is not spent until 27.
    const tight = layout(25, .duet, sidrig.MAX_SIDS);
    try tst.expectEqual(@as(usize, 1), tight.sids - tight.setup_rule);
    try tst.expectEqual(@as(usize, 1), tight.verbs - (tight.nums + 1)); // s40's blank survives
    try tst.expectEqual(@as(usize, 2), layout(26, .duet, sidrig.MAX_SIDS).sids -
        layout(26, .duet, sidrig.MAX_SIDS).setup_rule);

    // the floor keeps s40's blank now: the pre-s60 packing plus a breath
    const floor = layout(24, .duet, sidrig.MAX_SIDS);
    try tst.expectEqual(@as(?usize, null), floor.song_rule);
    try tst.expectEqual(@as(usize, 2), floor.name);
    try tst.expectEqual(@as(usize, 10), floor.setup_rule);
    try tst.expectEqual(@as(usize, 11), floor.sids);
    try tst.expectEqual(@as(usize, 19), floor.files);
}

// The wordmark stands in the room the page has to SPARE — never in a
// row of facts, never on the hint line, and at the floor never at all.
test "markBand: the wordmark's room clears both ends, and the floor has none" {
    // THE FLOOR DRAWS NO MARK — pinned as what that MEANS rather than as
    // "no band exists". XVII.A3 freed a FILES row, so the last rung now
    // finds a one-row band at 24 where it used to find none, and nothing
    // changed on screen: `markScale` will not take a box under
    // `logo_mark_min_px` OUTPUT pixels, and a text row is two of them.
    const floor = layout(24, .duet, sidrig.MAX_SIDS);
    for (0..MARK_RUNGS) |rung| {
        const px = if (markBand(24, floor, rung)) |b| (b.bot - b.top) * 2 else 0;
        try tst.expect(px < @as(usize, @intCast(theme.logo_mark_min_px)));
    }

    const roomy = layout(40, .duet, sidrig.MAX_SIDS);
    const band = markBand(40, roomy, 0).?;
    try tst.expect(band.top > roomy.last); // clear of the last chapter
    try tst.expect(band.bot < 40 - 2); // ... and of the ▸ hint
    try tst.expect(band.bot > band.top);
}

// THE LADDER (s63): every rung is roomier than the one before it, and
// none of them ever reaches a row of facts or the ▸ hint. m64's case
// was 36 rows — four empty rows under the page, two of them spent as
// clearance and the mark then too big for the other two.
test "markBand: the rungs only ever spend AIR, and each gives more room" {
    var rows: usize = 24;
    while (rows <= 80) : (rows += 1) {
        const l = layout(rows, .duet, sidrig.MAX_SIDS);
        var prev_h: usize = 0;
        for (0..MARK_RUNGS) |rung| {
            const b = markBand(rows, l, rung) orelse continue;
            try tst.expect(b.top > l.last); // never ON the last chapter
            try tst.expect(b.bot <= rows - 2); // never ON the ▸ hint
            try tst.expect(b.bot > b.top);
            try tst.expect(b.bot - b.top >= prev_h); // roomier, or the same
            prev_h = b.bot - b.top;
        }
    }
    // the 36-row cockpit: rung 0 has two rows, the last rung has five.
    // Both are one MORE than before XVII.A3, which gave the wordmark the
    // row the SWI POOL line used to stand on — a chapter that shortens
    // hands its room straight to the band under it.
    const l36 = layout(36, .duet, sidrig.MAX_SIDS);
    // (XXVIII A5's two rows went to the band: four and seven now)
    try tst.expectEqual(@as(usize, 4), markBand(36, l36, 0).?.bot - markBand(36, l36, 0).?.top);
    const wide = markBand(36, l36, MARK_RUNGS - 1).?;
    try tst.expectEqual(@as(usize, 7), wide.bot - wide.top);
    try tst.expectEqual(l36.last + 1, wide.top);
}

test "the sampling switch is on the SIDS header row of BOTH cockpits" {
    // s64. The knob is DUET's in every session shape — a SW module names
    // how many chips it has, never how reSID samples them — so it has to
    // be present, and reachable, in the buttons-only [SWM] form too.
    for ([_][]const widgets.FormWidget{ &FORM_WIDGETS, &FORM_WIDGETS_SWM }) |form| {
        var found: ?widgets.FormWidget = null;
        var first_chip: ?widgets.FormWidget = null;
        for (form) |w| {
            if (w.id == @intFromEnum(Wid.quality)) found = w;
            if (w.id == @intFromEnum(Wid.chip0)) first_chip = w;
        }
        const q = found orelse return error.NoQualitySwitch;
        // its LABEL is its value, so it walks with SHIFT+arrows (s59)
        try tst.expectEqual(widgets.FormKind.cycle, q.kind);
        // ... and it sits one row ABOVE the first chip: the table's
        // header line, which is where it is drawn
        try tst.expectEqual(first_chip.?.row - 1, q.row);
    }
}

test "the sampling switch is never hidden - the rig can always be re-sampled" {
    // Every other cockpit switch can vanish (a parked chip's PAN, a
    // button whose session shape is absent). This one may not: a form
    // can only reach a widget the mask leaves visible, and there is no
    // session shape in which the sampling method stops applying.
    var st = hud.State{};
    st.proj_form = .{ .widgets = &FORM_WIDGETS };
    var qi: usize = 0;
    for (FORM_WIDGETS, 0..) |w, i| {
        if (w.id == @intFromEnum(Wid.quality)) qi = i;
    }
    // ... with a chip on, with every chip parked, and with a rig away
    // from its fixed home (the one state that draws MOVE SIDS HOME
    // beside it, and the tightest the header row ever gets)
    try tst.expect((hiddenMask(&st) >> @intCast(qi)) & 1 == 0);
    st.rig = sidrig.Rig.init();
    try st.rig.setModel(0, .mos8580);
    try tst.expect((hiddenMask(&st) >> @intCast(qi)) & 1 == 0);
    st.rig.chips[0].chans = .{ 4, 5, 6 }; // free-form: away from home
    try tst.expect(rigIsAway(&st.rig));
    try tst.expect((hiddenMask(&st) >> @intCast(qi)) & 1 == 0);
}

test "s122: the mask reaches the WHOLE form - the synth switches past index 31 hide too" {
    // hud.State{} has no module, so the SYN and DUSK rows are not drawn
    // (synWant/duskWant = 0) and every one of their switches must be
    // hidden. The mask was a u32 and this form has 42 widgets: DUST3/4
    // and all eight DUSK switches sat past bit 31 and could never hide,
    // so a co-play's cursor walked onto switches it could not see.
    var st = hud.State{};
    st.proj_form = .{ .widgets = &FORM_WIDGETS };
    const m = hiddenMask(&st);
    var seen: usize = 0;
    for (FORM_WIDGETS, 0..) |w, i| {
        if (widSyn(w.id) != null or widDusk(w.id) != null) {
            try tst.expect((m >> @intCast(i)) & 1 == 1);
            seen += 1;
        }
    }
    try tst.expectEqual(@as(usize, sidrig.MAX_DUST + sidrig.MAX_DUSK), seen);
    try tst.expect(FORM_WIDGETS.len > 32); // the case that bit
}

// s108 — DUSK'S SWITCHES ARE A GRID, not a strip. m64's ask: the eight
// compact cells go to two rows of four in the DUST row's shape, so each
// switch can wear its slot's NAME instead of a digit you had to count
// along to. The FORM has to be the same grid the drawing paints, or
// DOWN from DUSK1 lands somewhere the eye did not point at.
test "the DUSK switches walk two rows of four, column-aligned" {
    for (0..sidrig.MAX_DUSK) |i| {
        const w = FORM_WIDGETS[focusOf(&FORM_WIDGETS, duskWid(i))];
        const first = FORM_WIDGETS[focusOf(&FORM_WIDGETS, duskWid(0))];
        try tst.expectEqual(first.row + @as(u8, @intCast(i / SLOTS_PER_ROW)), w.row);
        try tst.expectEqual(@as(u8, @intCast(i % SLOTS_PER_ROW)), w.col);
        // ... and every one of them is a value, so SHIFT+arrows step it
        try tst.expectEqual(widgets.FormKind.cycle, w.kind);
    }
    // the block sits UNDER DUST's row, which is the order SETUP draws
    const syn = FORM_WIDGETS[focusOf(&FORM_WIDGETS, synWid(0))];
    try tst.expectEqual(syn.row + 1, FORM_WIDGETS[focusOf(&FORM_WIDGETS, duskWid(0))].row);
}

// ... and the DRAWING agrees: DUSK's cells land on DUST's own column
// grid, DUSK5 directly under DUSK1 — and at the tight rung all eight
// are still on screen, because a switch you can reach beats a name you
// can read (the sampling knob's own rule, one table over).
test "drawSids: DUSK's two rows share DUST's grid, and the tight rung keeps all eight" {
    var c = try TextCanvas.init(tst.allocator, 100, 30);
    defer c.deinit();
    var st = hud.State{};
    var buf: [160]u8 = undefined;
    const dust_y = 1 + sidrig.MAX_SIDS; // drawSids' own arithmetic, y0 = 0

    drawSids(&c, &st, &buf, 0, 1, 2);
    try tst.expect(rowHas(&c, dust_y, VAL_X, "DUST1"));
    try tst.expect(rowHas(&c, dust_y + 1, VAL_X, "DUSK1"));
    try tst.expect(rowHas(&c, dust_y + 2, VAL_X, "DUSK5")); // under DUSK1
    // the fourth cell of each row sits on the same column
    const x4 = VAL_X + (SLOTS_PER_ROW - 1) * SLOT_W;
    try tst.expect(rowHas(&c, dust_y, x4, "DUST4"));
    try tst.expect(rowHas(&c, dust_y + 1, x4, "DUSK4"));
    try tst.expect(rowHas(&c, dust_y + 2, x4, "DUSK8"));
    // ... and four cells clear the 80-column floor: the last switch ends
    // at 72, which is why the grid is four wide and not five
    try tst.expect(x4 + 6 + 8 <= 80);

    c.clear();
    drawSids(&c, &st, &buf, 0, 1, 1); // the tight rung: one compact line
    try tst.expect(rowHas(&c, dust_y + 1, VAL_X, "1"));
    try tst.expect(rowHas(&c, dust_y + 1, VAL_X + 7 * 8, "8"));
    try tst.expect(!rowHas(&c, dust_y + 2, VAL_X, "DUSK5")); // no second row
}

/// Is `want` written at (x, y)? The canvas is the only place the
/// drawing's arithmetic is visible.
fn rowHas(c: *const TextCanvas, y: usize, x: usize, want: []const u8) bool {
    for (want, 0..) |ch, i| {
        if (x + i >= c.w or y >= c.h) return false;
        if (c.cells[y * c.w + x + i].ch != ch) return false;
    }
    return true;
}

test "focusOf: the bare launch's cursor finds OPEN in either table" {
    try tst.expectEqual(
        @as(u8, @intFromEnum(Wid.open)),
        FORM_WIDGETS[focusOf(&FORM_WIDGETS, .open)].id,
    );
    try tst.expectEqual(
        @as(u8, @intFromEnum(Wid.open)),
        FORM_WIDGETS_SWM[focusOf(&FORM_WIDGETS_SWM, .open)].id,
    );
}

