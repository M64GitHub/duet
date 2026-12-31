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
const recentpick = @import("recentpick.zig");
const swmod = duet.sid.swmod;
const itf = duet.it.format; // the tests' empty song (XXXIII's scroll walk)
const sidrig = duet.sid.rig;
const chordedit = @import("chordedit.zig"); // XVII.A3 — the PROJECT row's chord count
const configm = @import("../config.zig"); // XXXIII — the RECENT list's length, and `~` for its folders
const keymap = @import("keymap.zig");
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
    /// somewhere new. The morphing EXPORT .SWM button's other face,
    /// split out so each lives on its activity's row (m64's three-row
    /// ruling, session 37).
    save_swm_as,
    /// SAVE AS DUET (XXXIV.2h, 5d): a project around a lone module or a lone
    /// `.it`, so that its mixer has a home. It has the seat of `save_swm_as`,
    /// which a module needs only once it is in a project.
    save_as_duet,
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
    /// SID TIMING (XXXV.3b): EXACT / TIGHT, when a SID note's tone comes —
    /// the project's and no chip's, like QUALITY. A row of its own under the
    /// chips (the header row is full at 80 columns), and only where there is
    /// a SID half beside samples (`hasTiming`).
    timing,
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
    /// EXPORT .SID: the SID half, a module or the SID columns, as a C64 music
    /// file. It has the column of `coplay` and `save_swm_as`.
    export_sid,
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
    /// THE KEY LAYOUT, under it and the user's as well: Impulse Tracker's, SID-Wizard's, or a
    /// file of one's own.
    keys,
    /// ... and under that the big name of a page when one comes to it, ON or OFF.
    popup,
    /// ... and PULSE under it: whether the grid lights up with the notes.
    pulse,
    /// XXXIII THE RECENT LIST (s177, m64's design): `[ RECENT ]` on the
    /// save row, directly under OPEN, jumps the cursor (and the page's
    /// scroll) to the first entry of the list under FILES.
    recent,
    /// ... and the list's own rows, newest first: ENTER opens the file
    /// (over unsaved changes it asks, like every open), DEL takes it off
    /// the list. A row past the list's length is hidden.
    rec0,
    rec1,
    rec2,
    rec3,
    rec4,
    rec5,
    rec6,
    rec7,
    rec8,
    rec9,
    rec10,
    rec11,
};

/// THE RECENT LIST's rows — the config's length, one widget each.
pub const N_RECENT = configm.N_RECENT;

comptime {
    std.debug.assert(@intFromEnum(Wid.rec11) - @intFromEnum(Wid.rec0) + 1 == N_RECENT);
}

/// Recent entry `i`'s widget.
pub fn recWid(i: usize) Wid {
    return @enumFromInt(@intFromEnum(Wid.rec0) + @as(u8, @intCast(i)));
}
/// Which recent entry a widget is, or null.
pub fn widRec(id: u8) ?usize {
    const r0 = @intFromEnum(Wid.rec0);
    if (id >= r0 and id < r0 + N_RECENT) return id - r0;
    return null;
}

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

/// The module of a project goes out alone through SAVE SWM AS; a module that
/// is no project yet has SAVE AS for that, and SAVE AS DUET in this seat.
fn hasSaveSwmAs(st: *const hud.State) bool {
    return st.swm != null and (st.module != null or st.project != null);
}

/// A song that is one file and nothing else can get a project around it: a
/// module, or an `.it` (a chip or a synth switched on makes a duet of that,
/// and then SAVE writes the project).
fn hasSaveAsDuet(st: *const hud.State) bool {
    return !hasSaveSwmAs(st) and (st.swm != null or st.fileMode() == .it);
}

/// A .sid needs a SID half: a module, or the columns of a chip.
fn hasExportSid(st: *const hud.State) bool {
    return st.swm != null or (st.module != null and st.sidChanCount() > 0);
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
        if (w.id == @intFromEnum(Wid.save_swm_as) and !hasSaveSwmAs(st))
            m |= @as(u64, 1) << @intCast(i);
        if (w.id == @intFromEnum(Wid.save_as_duet) and !hasSaveAsDuet(st))
            m |= @as(u64, 1) << @intCast(i);
        if (w.id == @intFromEnum(Wid.export_swm) and
            !(st.module != null and st.sidChanCount() > 0))
            m |= @as(u64, 1) << @intCast(i);
        if (w.id == @intFromEnum(Wid.export_sid) and !hasExportSid(st))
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
        if (w.id == @intFromEnum(Wid.timing) and !hasTiming(st))
            m |= @as(u64, 1) << @intCast(i);
        // XXXIII: one row per entry the list HOLDS — the rest are not
        // drawn, so the cursor walking DOWN stops on the last file
        if (widRec(w.id)) |r| if (r >= st.recent.len) {
            m |= @as(u64, 1) << @intCast(i);
        };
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
// EXPORT .SWM — appear only when their session shape exists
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
    .{ .id = @intFromEnum(Wid.scheme), .kind = .cycle, .row = 0, .col = 2, .down_col = 3 },
    .{ .id = @intFromEnum(Wid.author), .kind = .text, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.gv), .kind = .num, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.mv), .kind = .num, .row = 1, .col = 2 },
    .{ .id = @intFromEnum(Wid.keys), .kind = .cycle, .row = 1, .col = 3, .down_col = 5 },
    .{ .id = @intFromEnum(Wid.speed), .kind = .num, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.tempo), .kind = .num, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.it_chans), .kind = .num, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.chan_hop), .kind = .num, .row = 2, .col = 3 },
    .{ .id = @intFromEnum(Wid.pat_hop), .kind = .num, .row = 2, .col = 4 },
    .{ .id = @intFromEnum(Wid.popup), .kind = .cycle, .row = 2, .col = 5, .down_id = @intFromEnum(Wid.pulse) },
    // under POPUP, in the row the numbers leave empty
    .{ .id = @intFromEnum(Wid.pulse), .kind = .cycle, .row = 2, .col = 6, .up_id = @intFromEnum(Wid.popup) },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.new_it), .kind = .button, .row = 3, .col = 2 },
    .{ .id = @intFromEnum(Wid.new_swm), .kind = .button, .row = 3, .col = 3 },
    .{ .id = @intFromEnum(Wid.coplay), .kind = .button, .row = 3, .col = 4 },
    // XXXIII: RECENT opens the save row under OPEN, and the row's other
    // buttons moved one seat right. The COLS ARE THE DRAWN COLUMNS (not
    // dense indices): SAVE sits under NEW IT with EXPORT .SWM under it,
    // SAVE AS under NEW SWM..., SAVE SWM AS under + CO-PLAY — so UP and
    // DOWN go where the eye points.
    .{ .id = @intFromEnum(Wid.recent), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 4, .col = 2 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 4, .col = 3 },
    // one seat, two shapes: a lone `.it`, or a co-play
    .{ .id = @intFromEnum(Wid.save_as_duet), .kind = .button, .row = 4, .col = 4 },
    .{ .id = @intFromEnum(Wid.save_swm_as), .kind = .button, .row = 4, .col = 4 },
    .{ .id = @intFromEnum(Wid.export_wav), .kind = .button, .row = 5, .col = 0 },
    .{ .id = @intFromEnum(Wid.export_swm), .kind = .button, .row = 5, .col = 2 },
    .{ .id = @intFromEnum(Wid.export_sid), .kind = .button, .row = 5, .col = 4 },
    .{ .id = @intFromEnum(Wid.home_rig), .kind = .button, .row = 6, .col = 0 },
    // ... and the SAMPLING switch shares that row: the SIDS header line
    // carries the table's two page-level controls, one at each end
    // ... and DOWN goes to SID TIMING under it. It is hidden only with every chip off, and
    // then PAN is, too: DOWN is the first MODEL
    .{ .id = @intFromEnum(Wid.quality), .kind = .cycle, .row = 6, .col = 1, .down_col = 2 },
    // THE SIDS TABLE — one row per chip, and the rows exist whether the
    // chip is live or not so the CAP is visible without being hunted for.
    // Both switches are `.cycle`: their label IS their value, so SHIFT+
    // arrows step them like every other value on the page (s59) and ENTER
    // stays the one-way walk it always was.
    .{ .id = @intFromEnum(Wid.chip0), .kind = .cycle, .row = 7, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan0), .kind = .cycle, .row = 7, .col = 1 },
    // the SID half's timing (XXXV.3b) stands under QUALITY (m64: those two belong together), at
    // the right end of the first chip's row. DOWN goes on with that row's MODEL: the walk down the
    // page leaves no field out
    .{ .id = @intFromEnum(Wid.timing), .kind = .cycle, .row = 7, .col = 2, .down_id = @intFromEnum(Wid.chip0) },
    .{ .id = @intFromEnum(Wid.chip1), .kind = .cycle, .row = 8, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan1), .kind = .cycle, .row = 8, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip2), .kind = .cycle, .row = 9, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan2), .kind = .cycle, .row = 9, .col = 1 },
    .{ .id = @intFromEnum(Wid.chip3), .kind = .cycle, .row = 10, .col = 0 },
    .{ .id = @intFromEnum(Wid.pan3), .kind = .cycle, .row = 10, .col = 1 },
    // ... and DUST's four slots under them (XIII). Same table, same
    // walk: a SYN slot is a chip you cannot buy anywhere else.
    .{ .id = @intFromEnum(Wid.syn0), .kind = .cycle, .row = 12, .col = 0 },
    .{ .id = @intFromEnum(Wid.syn1), .kind = .cycle, .row = 12, .col = 1 },
    .{ .id = @intFromEnum(Wid.syn2), .kind = .cycle, .row = 12, .col = 2 },
    .{ .id = @intFromEnum(Wid.syn3), .kind = .cycle, .row = 12, .col = 3 },
    // ... and DUSK's eight under them (XIV), TWO ROWS OF FOUR since
    // s108 — the DUST row's own grid, one block down. The form rows are
    // the DRAWN rows, so DOWN from DUSK1 lands on DUSK5, which is the
    // cell directly under it.
    .{ .id = @intFromEnum(Wid.dusk0), .kind = .cycle, .row = 13, .col = 0 },
    .{ .id = @intFromEnum(Wid.dusk1), .kind = .cycle, .row = 13, .col = 1 },
    .{ .id = @intFromEnum(Wid.dusk2), .kind = .cycle, .row = 13, .col = 2 },
    .{ .id = @intFromEnum(Wid.dusk3), .kind = .cycle, .row = 13, .col = 3 },
    .{ .id = @intFromEnum(Wid.dusk4), .kind = .cycle, .row = 14, .col = 0 },
    .{ .id = @intFromEnum(Wid.dusk5), .kind = .cycle, .row = 14, .col = 1 },
    .{ .id = @intFromEnum(Wid.dusk6), .kind = .cycle, .row = 14, .col = 2 },
    .{ .id = @intFromEnum(Wid.dusk7), .kind = .cycle, .row = 14, .col = 3 },
    // XXXIII THE RECENT LIST, under FILES: one row per entry, newest
    // first (the rows past the list's length are hidden)
} ++ recentRows(15);

/// The RECENT list's twelve rows from form row `first` down, column 0.
fn recentRows(comptime first: u8) [N_RECENT]widgets.FormWidget {
    var r: [N_RECENT]widgets.FormWidget = undefined;
    for (&r, 0..) |*w, i| w.* = .{
        .id = @intFromEnum(recWid(i)),
        .kind = .button,
        .row = first + @as(u8, @intCast(i)),
        .col = 0,
    };
    return r;
}

/// SWM-only sessions: no IT fields to edit — the cockpit is the same
/// three activity rows (same Wid ids, so projNav's handlers serve
/// both) + THE SIDS TABLE, which since X.3 is the same table the duet
/// form carries with the file-owned rows made read-only rather than
/// hidden (it replaced a single whole-rig MODEL switch that could not
/// tell a `.sws`'s two chips apart). SAVE AS is this session's own
/// save-somewhere-new; in a project of its own it is the project's, and the
/// co-play's split-out button is here as well (XXXIV.2h).
pub const FORM_WIDGETS_SWM = [_]widgets.FormWidget{
    // ITS OWN SONG BLOCK since s79 (m64: *"we can already fill in the
    // song name from the SID-Wizard tune — should also make it editable
    // — else we can not name our tune, author, and what SID WIZARD
    // provides there"*). The page opened on its buttons before, which
    // meant a `.swm` was the one document in DUET you could not NAME.
    .{ .id = @intFromEnum(Wid.sw_name), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.scheme), .kind = .cycle, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.sw_author), .kind = .text, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.keys), .kind = .cycle, .row = 1, .col = 1, .down_col = 5 },
    .{ .id = @intFromEnum(Wid.sw_speed), .kind = .num, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.sw_hilite), .kind = .num, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.sw_ptnlen), .kind = .num, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.popup), .kind = .cycle, .row = 2, .col = 5, .down_id = @intFromEnum(Wid.pulse) },
    // under POPUP, in the row the numbers leave empty
    .{ .id = @intFromEnum(Wid.pulse), .kind = .cycle, .row = 2, .col = 6, .up_id = @intFromEnum(Wid.popup) },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.new_it), .kind = .button, .row = 3, .col = 2 },
    .{ .id = @intFromEnum(Wid.new_swm), .kind = .button, .row = 3, .col = 3 },
    .{ .id = @intFromEnum(Wid.coplay), .kind = .button, .row = 3, .col = 4 },
    .{ .id = @intFromEnum(Wid.recent), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 4, .col = 2 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 4, .col = 3 },
    // one seat, two shapes: a lone module, or one in its project
    .{ .id = @intFromEnum(Wid.save_as_duet), .kind = .button, .row = 4, .col = 4 },
    .{ .id = @intFromEnum(Wid.save_swm_as), .kind = .button, .row = 4, .col = 4 },
    .{ .id = @intFromEnum(Wid.export_wav), .kind = .button, .row = 5, .col = 0 },
    .{ .id = @intFromEnum(Wid.export_sid), .kind = .button, .row = 5, .col = 4 },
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
} ++ recentRows(11);

// --------------------------------------------------- THE VERTICAL RHYTHM

/// Which cockpit this is: the duet's full form, or the buttons-only
/// `[SWM]` one. The two pages carry different rows above the SETUP
/// rule and nothing else differs, so one layout serves both.
pub const Shape = enum { duet, swm };

/// WHERE EVERY ROW OF THE COCKPIT LANDS — computed once as data instead
/// of spelled into the draw code. That is what makes "one blank row
/// under every chapter rule" (m64, s60) a knob rather than a sweep of
/// hand-counted `+1`s, and what lets a test walk every shape and prove
/// every chapter lands in order.
///
/// **THE PAGE SCROLLS (XXXIII, s177 — m64's s92 rule, SCROLL BEFORE
/// SACRIFICE, reaching the cockpit at last).** From s60 to s176 this was
/// a function of the terminal's HEIGHT: the page was laid out rich and
/// DEGRADED to fit — the SONG rule went first, then the air under each
/// rule, then the breath above it, and the synth rows had a ladder of
/// their own that left the 80x24 floor with no DUSK at all. The RECENT
/// list made the page longer than any window can promise to hold, so
/// the page is now ALWAYS the rich one, and a window too short for it
/// scrolls (`followScroll` keeps the cursor's row in view; the header,
/// the ▸ hint and the footer never move).
pub const Layout = struct {
    /// The `── SONG ──` rule (always drawn since XXXIII; still optional
    /// in the type, so the drawing's `if` stays honest).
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
    /// XXXIII: the RECENT list's first row (its label rides it), after
    /// one breath under the inventory.
    recent: usize = 0,
    /// The last content row — the list's last entry, or its one
    /// "nothing yet" line. A window shows it without scrolling when
    /// `last + BELOW <= h`; below it belong the ▸ hint (`h - 2`) and the
    /// footer.
    last: usize = 0,
};

pub fn layout(shape: Shape, chip_rows: usize) Layout {
    return layoutRows(shape, chip_rows, 0);
}

/// ... and with the rows under the chips: SID TIMING and the synths' (XIII
/// DUST, XIV DUSK). `syn_rows` counts them all.
pub fn layoutRows(shape: Shape, chip_rows: usize, syn_rows: usize) Layout {
    // the TALLEST inventory each shape has (the duet's is co-play's
    // three rows), and the empty list's one line
    return layoutInv(shape, chip_rows, syn_rows, invRows(shape, true), 0);
}

/// HOW MANY ROWS THE FILES CHAPTER LISTS (s108, shortened by XVII.A3).
/// A duet's inventory is IT SONG + PROJECT, with the module's own row
/// between them ONLY in co-play; the `[SWM]` page lists the module and
/// the project. Until s108 the duet always paid for four, holding the
/// module's row blank when there was no module — and a blank row INSIDE
/// a chapter reads as a hole, not as air.
///
/// XVII.A3 took one more: the SWI POOL row was a FILES row for
/// something that has no files any more, so its inventory moved onto
/// the PROJECT line's own counts, where the chords and the two synth
/// banks already needed saying.
pub fn invRows(shape: Shape, has_swm: bool) usize {
    if (shape == .swm) return 2;
    return if (has_swm) 3 else 2;
}

/// What a fitting page leaves under its last row: the ▸ hint and the
/// footer, with `last + BELOW <= h` the test (XXVIII A5 took the page
/// rule out of it).
pub const BELOW: usize = 3;

/// The page, whole. `recent_n` is how many entries the RECENT list
/// holds; an empty list still draws its one line, which says how a song
/// gets onto it.
pub fn layoutInv(shape: Shape, chip_rows: usize, syn_rows: usize, inv_rows: usize, recent_n: usize) Layout {
    var l = Layout{};
    var y: usize = hud.BODY_TOP; // under the header band
    const lead: usize = 1; // the blank ABOVE a rule (m64's s40 ask)
    const air: usize = 1; // ... and BELOW one (m64's s60 ask)
    // BOTH SHAPES OPEN ON THE SONG BLOCK since s79 — a `.swm` has a
    // name, an author and settings of its own, and the page that used
    // to start at the buttons was the reason you could not type them.
    y += lead;
    l.song_rule = y;
    y += 1 + air;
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
    y += 1 + chip_rows + syn_rows + 1; // the header, the table, the describe line
    y += lead;
    l.files_rule = y;
    y += 1 + air;
    l.files = y;
    y += inv_rows + lead; // the inventory, then a breath before the list
    l.recent = y;
    l.last = y + @max(recent_n, 1) - 1;
    return l;
}

/// THE LAYOUT THIS SESSION'S COCKPIT IS DRAWN WITH — shape, chip count,
/// synth rows and the list's length read off the state, so the text
/// pass, the pixel pass, the scroll and the key path cannot disagree
/// about where a row is.
pub fn layoutFor(st: *const hud.State) Layout {
    if (st.module == null) return layoutInv(.swm, fileOwnedChips(st) orelse 1, 0, invFor(st), st.recent.len);
    return layoutInv(
        .duet,
        fileOwnedChips(st) orelse sidrig.MAX_SIDS,
        synRows(st) + duskRows(st),
        invFor(st),
        st.recent.len,
    );
}

/// The FILES height THIS session draws — the one number the layout and
/// the drawing both have to agree on.
fn invFor(st: *const hud.State) usize {
    return invRows(if (st.module == null) .swm else .duet, st.swm != null);
}

/// XXXV.3b — is there a SID half that can stand beside samples: SID columns,
/// or a co-play's module? A lone module plays its own timing and has no
/// switch, an `.it` without a chip has no SID.
pub fn hasTiming(st: *const hud.State) bool {
    return st.module != null and (st.swm != null or st.rig.sdChanCount() > 0);
}

/// The first row under the chips.
fn underChips(st: *const hud.State) usize {
    return 1 + (fileOwnedChips(st) orelse sidrig.MAX_SIDS);
}

/// HOW MANY SYN ROWS THIS SESSION'S SETUP TABLE DRAWS (XIII): one for
/// the four switches, and one more for the sentence that only exists
/// while a slot is armed. NONE outside a duet — DUST is STRICT DUET
/// (ruling 4), and a row that could only ever refuse is furniture. The
/// refusal still exists on the door you CAN reach (`cycleDustSlot`),
/// where it can name the shape that works. Since XXXIII no height takes
/// a row away: the page scrolls instead.
pub fn synRows(st: *const hud.State) usize {
    if (st.module == null or st.swm != null) return 0;
    return if (st.rig.dustCount() > 0) 2 else 1;
}

/// XIV — DUSK's own rows: the switches are TWO rows of four (s108, the
/// DUST row's shape), plus the sentence while a slot is armed. The
/// one-line compact rung the 80x24 floor used to fall back to went with
/// the ladder (XXXIII): every height draws the grid now.
pub fn duskRows(st: *const hud.State) usize {
    if (st.module == null or st.swm != null) return 0;
    return if (st.rig.duskCount() > 0) 3 else 2;
}

// ------------------------------------------------- XXXIII THE SCROLL

/// How many content rows a window `h` tall can scroll by: 0 when the
/// whole page fits (the pre-XXXIII test, `last + BELOW <= h`, exactly).
pub fn maxScroll(st: *const hud.State, h: usize) usize {
    return (layoutFor(st).last + BELOW) -| h;
}

/// The content row a widget is DRAWN on — the drawing's own arithmetic,
/// read back, so the scroll can bring the cursor's row into view.
pub fn widY(st: *const hud.State, L: Layout, id: u8) usize {
    if (widRec(id)) |r| return L.recent + r;
    if (widChip(id)) |ci| return L.sids + 1 + ci;
    if (widSyn(id) != null) return L.sids + underChips(st);
    if (widDusk(id)) |d| return L.sids + underChips(st) + synRows(st) + d / SLOTS_PER_ROW;
    return switch (@as(Wid, @enumFromInt(id))) {
        .name, .sw_name, .ins_mode, .scheme => L.name,
        .author, .sw_author, .gv, .mv, .keys => L.author,
        .speed, .tempo, .it_chans, .chan_hop, .pat_hop, .sw_speed, .sw_hilite, .sw_ptnlen, .popup => L.nums,
        .pulse => L.nums + 1,
        .open, .new, .new_it, .new_swm, .coplay => L.verbs,
        .recent, .save, .save_as, .save_swm_as, .save_as_duet => L.verbs + 1,
        .export_wav, .export_swm, .export_sid => L.verbs + 2,
        .home_rig, .quality => L.sids,
        .timing => L.sids + 1,
        else => L.name,
    };
}

/// KEEP THE CURSOR'S ROW IN THE WINDOW (and the scroll inside its
/// range — a window that grew, or a list that shrank, pulls it back).
/// The page's first form row scrolls all the way home, so its chapter
/// rule comes with it; any other row keeps one row of context above it.
pub fn followScroll(st: *hud.State, h: usize) void {
    const L = layoutFor(st);
    const max_s = (L.last + BELOW) -| h;
    var s = @min(st.proj_scroll, max_s);
    if (st.proj_form.widgets.len > 0 and h > hud.BODY_TOP + BELOW) {
        const fw = st.proj_form.focused();
        if (fw.row == 0) {
            s = 0;
        } else {
            const y = widY(st, L, fw.id);
            const bottom = h - BELOW; // the last content row on screen, unscrolled
            if (y < hud.BODY_TOP + s + 1) s = (y -| 1) -| hud.BODY_TOP;
            if (y > bottom + s) s = y - bottom;
        }
    }
    st.proj_scroll = @min(s, max_s);
}

/// `[ RECENT ]`'s scroll: the list's first row near the top of the
/// window (one row of the chapter above it for context), or as far as
/// the page goes.
pub fn scrollToRecent(st: *hud.State, h: usize) void {
    const L = layoutFor(st);
    st.proj_scroll = @min((L.recent -| 1) -| hud.BODY_TOP, (L.last + BELOW) -| h);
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
    const l = layoutFor(st);
    // a page that has to SCROLL has no room to spare (XXXIII)
    if (l.last + BELOW > rows) return;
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

/// ALT+UP and ALT+DOWN go from heading to heading: SONG, SETUP, FILES, to the first field under
/// it. Upwards the first stop is the heading one stands under. The ends hold.
pub fn jumpSection(st: *hud.State, up: bool) void {
    const f = &st.proj_form;
    f.setHidden(hiddenMask(st));
    var stops: [3]?usize = .{ null, null, null };
    for (f.widgets, 0..) |w, i| {
        if (f.isHidden(i)) continue;
        const s = @intFromEnum(sectionOf(@enumFromInt(w.id)));
        // SETUP opens with the chips, not with the switches of its heading's line
        if (stops[s] == null or (w.id == @intFromEnum(Wid.chip0))) stops[s] = i;
    }
    const here = @intFromEnum(sectionOf(@enumFromInt(f.focused().id)));
    if (up) {
        if (stops[here]) |first| if (f.focus != first) {
            f.focus = first;
            return;
        };
        var s = here;
        while (s > 0) {
            s -= 1;
            if (stops[s]) |i| {
                f.focus = i;
                return;
            }
        }
    } else for (stops[here + 1 ..]) |stop| if (stop) |i| {
        f.focus = i;
        return;
    };
}

const Section = enum(u2) { song, setup, files };

/// Under which of the page's three headings a field is drawn.
fn sectionOf(w: Wid) Section {
    if (widRec(@intFromEnum(w)) != null) return .files;
    return switch (w) {
        .name, .ins_mode, .scheme, .author, .gv, .mv, .speed, .tempo, .it_chans, .chan_hop, .pat_hop => .song,
        .sw_name, .sw_author, .sw_speed, .sw_hilite, .sw_ptnlen => .song,
        .open, .new, .new_it, .new_swm, .coplay, .recent, .save, .save_as, .save_as_duet, .save_swm_as, .export_wav, .export_swm, .export_sid, .keys, .popup, .pulse => .song,
        else => .setup,
    };
}

/// The EXPORT .SWM button names the FILE the rig will actually produce
/// — a two-chip duet exports .sws, and a button that still said ".SWM"
/// would be the last thing you read before finding out otherwise. (The
/// old morphing button's other face is `save_swm_as`, its own widget
/// on the save row since the three-row ruling.)
fn swmButtonLabel(st: *const hud.State, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "EXPORT {s}", .{
        swExtUpper(st.rig.activeCount(), buf[24..]),
    }) catch "EXPORT .SWM";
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

/// KEYS, POPUP and PULSE, right under COLOURS and as wide, where the rows have room for them:
/// `from` is where the fields of the first two rows end. A window too narrow has the three side by
/// side in the row below the numbers, which is empty.
fn drawSwitches(c: *TextCanvas, st: *const hud.State, L: Layout, from: usize, fw: ?Wid) void {
    comptime var widest: usize = 0;
    inline for (theme.SCHEMES) |sc| widest = @max(widest, sc.name.len);
    const label_w = 8;
    const at = c.w -| 1 - (widest + 4);
    const room = at >= from + label_w;
    const all = [_]struct { x: usize, y: usize, label: []const u8, word: []const u8, on: bool }{
        .{ .x = at, .y = if (room) L.author else L.nums + 1, .label = "KEYS", .word = st.layout.label(), .on = fw == .keys },
        .{
            .x = if (room) at else at - (widest + 4 + label_w + 2),
            .y = if (room) L.nums else L.nums + 1,
            .label = "POPUP",
            .word = if (st.big_name) "ON" else "OFF",
            .on = fw == .popup,
        },
        .{
            .x = if (room) at else at - 2 * (widest + 4 + label_w + 2),
            .y = L.nums + 1,
            .label = "PULSE",
            .word = st.pulse.label(),
            .on = fw == .pulse,
        },
    };
    for (all) |b| {
        var pad: [widest]u8 = @splat(' ');
        @memcpy(pad[0..b.word.len], b.word);
        c.putStr(b.x - label_w, b.y, b.label, theme.chan_hdr, theme.bg);
        widgets.button(c, b.x, b.y, &pad, b.on);
    }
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
    // ... and SID TIMING (XXXV.3b) under it, both boxes one width. Beside MOVE SIDS HOME in a
    // narrow window it takes the row's own end, so that its word stays
    var room_1 = c.w; // the first chip's row ends where it begins
    if (hasTiming(st)) {
        const word = st.rig.timing.word();
        var pad: [sidrig.Quality.resample.label().len]u8 = @splat(' ');
        @memcpy(pad[0..word.len], word);
        const tright = if (qright >= qmin + qsw + 11) qright else c.w -| 1;
        const tx = tright - qsw - 11;
        c.putStr(tx, y0 + 1, "SID TIMING", theme.chan_hdr, theme.bg);
        widgets.button(c, tright - qsw, y0 + 1, &pad, fw == .timing);
        room_1 = tx - 1;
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
                const long = std.fmt.bufPrint(buf, "-- {d} cells parked, switch on to get them back --", .{parked}) catch "";
                const s = if (i > 0 or VAL_X + 11 + long.len <= room_1) long else std.fmt.bufPrint(buf, "-- {d} cells parked --", .{parked}) catch "";
                c.putStr(VAL_X + 11, y, s, theme.text_dim, theme.bg);
            } else {
                c.putStr(VAL_X + 11, y, "--", theme.dots, theme.bg);
            }
        }
    }

    const under = y0 + underChips(st);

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
        const y = under;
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
        const y = under + syn_n;
        c.putStr(X, y, "DUSK", theme.sid_hdr, theme.bg);
        var dbuf2: [8]u8 = undefined;
        for (0..sidrig.MAX_DUSK) |i| {
            const x = VAL_X + (i % SLOTS_PER_ROW) * SLOT_W;
            const ry = y + i / SLOTS_PER_ROW;
            const on = st.rig.dusk[i].on;
            c.putStr(x, ry, std.fmt.bufPrint(&dbuf2, "DUSK{d}", .{i + 1}) catch "DUSK?", if (on) theme.chan_hdr else theme.text_dim, theme.bg);
            widgets.button(c, x + 6, ry, if (on) "ON  " else "off ", fw == duskWid(i));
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
                DOT ++ "{s}", .{
                cn, plural(cn), src, cn * sidrig.VOICES, swInstCap(cn),
                @as([]const u8, if (st.project != null)
                    "MODEL and PAN: in the .zon"
                else
                    "MODEL: .chip file" ++ DOT ++ "PAN: not saved"),
            }) catch "";
        putJoined(c, X + 2, under, s, theme.text_dim);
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
        putJoined(c, X + 2, under + 1, ds, theme.text_dim);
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
        putJoined(c, X + 2, under + syn_n + 2, ks, theme.text_dim);
    }
    putJoined(c, X + 2, under + syn_n + dusk_n_rows, s, theme.text_dim);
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
    var buf: [160]u8 = undefined;

    hud.drawHeader(c, st);

    // XXXIII THE PAGE SCROLLS: every chapter is drawn through a window
    // `proj_scroll` rows down the page. The header above it and the ▸
    // hint + footer below it are the page's furniture and never move —
    // the view drops any content row that would land on them.
    var view = c.viewScroll(st.proj_scroll, hud.BODY_TOP, BELOW - 1);
    const v = &view;
    const L = layoutFor(st);
    // the window's own scrollbar, in the column every chapter rule
    // stops short of — drawn only when the page does not fit, and drawn
    // FIRST: at 80 columns `+ CO-PLAY`'s bracket and MOVE SIDS HOME
    // reach that column, and a fact wins over furniture
    widgets.scrollbar(
        c,
        c.w -| 1,
        hud.BODY_TOP,
        c.h -| (BELOW - 1) -| hud.BODY_TOP,
        L.last + 1 - hud.BODY_TOP,
        c.h -| (BELOW - 1) -| hud.BODY_TOP,
        st.proj_scroll,
    );

    if (st.module) |m| {
        drawDuetBody(v, st, m, &buf, L);
    } else {
        // SWM-only session: the module's OWN song block (s79), then the
        // cockpit's three activity rows — NEW SWM starts another tune
        // from scratch (IV.3)
        const fw = focusedWid(st);
        drawSwmSong(v, st, &buf, L, fw);
        drawVerbs(v, st, L, fw);
        v.putStr(X, L.prose, "SWM session - this module brings its own chips; there is no IT song to edit.", theme.text, theme.bg);
        putJoined(v, X, L.prose + 1, if (st.project != null)
            "SAVE writes the .zon and the module" ++ DOT ++ "the .zon keeps the mixer."
        else
            std.fmt.bufPrint(&buf, "SAVE writes the {s}" ++ DOT ++ "{s}", .{ sessSwExt(st), @as([]const u8, if (v.w >= 90)
                "SAVE AS picks a new file" ++ DOT ++ "SAVE AS DUET keeps the mixer, too."
            else
                "SAVE AS: a new file" ++ DOT ++ "SAVE AS DUET keeps the mixer") }) catch "", theme.text_dim);
        // X.3: the SETUP table, in this shape too — the whole-rig MODEL
        // button it replaces could only say ONE thing for every chip,
        // which is the wrong answer the moment a .sws is open (real
        // multi-SID rigs mix a 6581 with an 8580 on purpose)
        sectionRule(v, L.setup_rule, " SETUP ");
        drawSids(v, st, &buf, L.sids, synRows(st), duskRows(st));
        sectionRule(v, L.files_rule, " FILES ");
        drawSwmInfo(v, st, &buf, L.files);
        // the PROJECT row sits in FILES here too (s60) — it names the
        // session, which is what that chapter is a list of
        drawProject(v, st, L.files + 1);
    }
    drawRecent(v, st, &buf, L.recent);
    drawFieldHint(c, st, &buf);
    footer(c, st);
}

/// THE THREE ACTIVITY ROWS (m64's session-37 ruling): open+new, save,
/// export — each conditional button on its activity's line. Both
/// shapes draw the same cells (the `[SWM]` form has no EXPORT .SWM, and
/// SAVE AS DUET where SAVE SWM AS stands otherwise). XXXIII put RECENT under OPEN and moved the save
/// row's buttons one seat right, onto the grid the rows above and below
/// already keep: SAVE under NEW IT (and over EXPORT .SWM), SAVE AS under
/// NEW SWM..., SAVE SWM AS under + CO-PLAY.
fn drawVerbs(c: *TextCanvas, st: *const hud.State, L: Layout, fw: ?Wid) void {
    widgets.button(c, VAL_X, L.verbs, "OPEN", fw == .open);
    widgets.button(c, VAL_X + 9, L.verbs, "NEW", fw == .new);
    widgets.button(c, VAL_X + 18, L.verbs, "NEW IT", fw == .new_it);
    widgets.button(c, VAL_X + 30, L.verbs, "NEW SWM...", fw == .new_swm);
    widgets.button(c, VAL_X + 45, L.verbs, coplayLabel(st), fw == .coplay);
    widgets.button(c, VAL_X, L.verbs + 1, "RECENT", fw == .recent);
    widgets.button(c, VAL_X + 18, L.verbs + 1, "SAVE", fw == .save);
    widgets.button(c, VAL_X + 30, L.verbs + 1, "SAVE AS", fw == .save_as);
    if (hasSaveSwmAs(st))
        widgets.button(c, VAL_X + 45, L.verbs + 1, "SAVE SWM AS", fw == .save_swm_as)
    else if (hasSaveAsDuet(st))
        widgets.button(c, VAL_X + 45, L.verbs + 1, "SAVE AS DUET", fw == .save_as_duet);
    widgets.button(c, VAL_X, L.verbs + 2, "EXPORT WAV", fw == .export_wav);
    if (st.module != null and st.sidChanCount() > 0) {
        // says what it DOES: the SD columns become a real module, and
        // the label names the file the RIG will produce
        var swmb: [32]u8 = undefined;
        widgets.button(c, VAL_X + 18, L.verbs + 2, swmButtonLabel(st, &swmb), fw == .export_swm);
    }
    if (hasExportSid(st))
        widgets.button(c, VAL_X + 45, L.verbs + 2, "EXPORT .SID", fw == .export_sid);
}

/// The duet (and co-play) cockpit's body: the IT song's fields, the
/// verbs, SETUP, and FILES down to the PROJECT row.
fn drawDuetBody(c: *TextCanvas, st: *const hud.State, m: anytype, buf: *[160]u8, L: Layout) void {
    const fw = focusedWid(st);
    const editing = st.proj_form.editing;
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
    drawSwitches(c, st, L, VAL_X + 59, fw);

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

    drawVerbs(c, st, L, fw);

    sectionRule(c, L.setup_rule, " SETUP ");
    drawSids(c, st, buf, L.sids, synRows(st), duskRows(st));

    sectionRule(c, L.files_rule, " FILES ");

    // ---- the files ----------------------------------------------------
    c.putStr(X, fy, "IT SONG", theme.ins_col, theme.bg);
    if (st.module_path) |p| {
        line(c, VAL_X, fy, buf, "{s}{s}", .{ base(p), if (st.dirty) " *" else "" });
    } else {
        line(c, VAL_X, fy, buf, "(unsaved{s} - SAVE writes .zon + .it)", .{if (st.dirty) " *" else ""});
    }
    // the counts sit on the right edge — the same column every FILES
    // row's tail speaks, and the 80-col floor keeps them whole
    countsLine(c, fy, buf, "{d} pattern{s}" ++ DOT ++ "{d} sample{s}" ++ DOT ++ "{d} instrument{s}", .{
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
    // chapter reads as a hole in the list rather than as air.
    if (st.swm != null) {
        drawSwmInfo(c, st, buf, fy + 1);
        drawProject(c, st, fy + 2);
    } else {
        drawProject(c, st, fy + 1);
    }
}

/// XXXIII THE RECENT LIST (m64's design, s177): the songs this machine
/// opened or saved last, newest first, under the FILES inventory — on a
/// tall window the whole list is simply THERE, on a short one the page
/// scrolls to it (`[ RECENT ]` jumps). One row per file: the NAME (the
/// focus look when the cursor is on it), its FOLDER dim beside it (cut
/// from the left, so the end of the path — the part that tells two
/// `song.zon`s apart — survives), and on the counts column what the
/// file IS, plus `open now` on the session's own file. The full path
/// is the ▸ hint's while the row is focused.
fn drawRecent(c: *TextCanvas, st: *const hud.State, buf: []u8, y0: usize) void {
    const fw = focusedWid(st);
    c.putStr(X, y0, "RECENT", theme.chan_hdr, theme.bg);
    if (st.recent.len == 0) {
        c.putStr(VAL_X, y0, "nothing yet - a song you open or save lands here", theme.text_dim, theme.bg);
        return;
    }
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    const home = configm.homeDir(&hbuf);
    for (st.recent, 0..) |p, i| {
        const y = y0 + i;
        const name = base(p);
        const shown = name[0..@min(name.len, NAME_W)];
        if (fw == recWid(i)) {
            widgets.valueChip(c, VAL_X, y, NAME_W, shown, true, false);
        } else {
            c.putStr(VAL_X, y, shown, theme.text_bright, theme.bg);
        }
        // the tail first, so the folder knows where it has to stop
        const tail = std.fmt.bufPrint(buf, "{s}{s}", .{
            recentKind(p), if (st.recent_cur == i) DOT ++ "open now" else "",
        }) catch "";
        const tx = @max(c.w -| tail.len -| 2, VAL_X + 28);
        putJoined(c, tx, y, tail, theme.text_dim);
        const fx = VAL_X + NAME_W + 2;
        if (tx > fx + 1) {
            var fbuf: [std.fs.max_path_bytes]u8 = undefined;
            const folder = tildeDir(p, home, &fbuf);
            const room = tx - fx - 1;
            if (folder.len <= room) {
                c.putStr(fx, y, folder, theme.text_dim, theme.bg);
            } else if (room > 1) {
                // cut from the LEFT: `…/gallery/duet` says more than
                // `~/m64/space_64/du…`
                c.put(fx, y, 0x2026, theme.dots, theme.bg); // …
                c.putStr(fx + 1, y, folder[folder.len - (room - 1) ..], theme.text_dim, theme.bg);
            }
        }
    }
}

/// CTRL+P here: the same list as a popup, the folder of the chosen one in full below it, and
/// between the two the WELCOME of the first start.
pub fn drawRecentPopup(c: *TextCanvas, st: *const hud.State) void {
    const w: usize = 60;
    const p = &st.recent_pick;
    const n = recentpick.count(st.recent, p.filter());
    const h = recentpick.VIS + 7;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    widgets.frame(c, x0, y0, w, h, " RECENT FILES ");
    for (0..@min(n, recentpick.VIS)) |i| {
        const at = recentpick.nth(st.recent, p.filter(), i) orelse break;
        const path = st.recent[at];
        const y = y0 + 1 + i;
        const on = i == p.sel;
        const fg = if (on) theme.bg else theme.text_bright;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        const kind = recentKind(path);
        var tb: [32]u8 = undefined;
        const tail = std.fmt.bufPrint(&tb, "{s}{s}", .{ if (st.recent_cur == at) "open now  " else "", kind }) catch kind;
        const name = base(path);
        c.putStr(x0 + 3, y, name[0..@min(name.len, w - 8 - tail.len)], fg, bg);
        c.putStr(x0 + w - 3 - tail.len, y, tail, if (on) fg else theme.text_dim, bg);
    }
    if (st.recent.len == 0)
        c.putStr(x0 + 3, y0 + 1, "no file yet - a song you open or save is listed here", theme.text_dim, theme.bg);
    const pick = p.selected(st.recent);
    if (p.hasWelcome()) {
        const y = y0 + 2 + @max(@min(n, recentpick.VIS), 1);
        const on = pick != null and pick.? == .welcome;
        const fg = if (on) theme.bg else theme.text_bright;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        c.putStr(x0 + 3, y, recentpick.WELCOME, fg, bg);
    }
    const room = w - 6;
    if (pick) |pk| if (pk == .welcome)
        c.putStr(x0 + 3, y0 + h - 3, "the first steps, as DUET shows them at its first start", theme.text_dim, theme.bg)
    else {
        const at = pk.file;
        var hbuf: [std.fs.max_path_bytes]u8 = undefined;
        var fbuf: [std.fs.max_path_bytes]u8 = undefined;
        const folder = tildeDir(st.recent[at], configm.homeDir(&hbuf), &fbuf);
        const cut = folder.len -| room;
        c.putStr(x0 + 3, y0 + h - 3, folder[cut..], theme.text_dim, theme.bg);
        if (cut > 0) c.put(x0 + 3, y0 + h - 3, 0x2026, theme.dots, theme.bg); // …
    } else c.putStr(x0 + 3, y0 + h - 3, "nothing matches - BACKSPACE widens it", theme.text_dim, theme.bg);
    var kb: [64]u8 = undefined;
    const foot = if (p.n > 0) std.fmt.bufPrint(&kb, " /{s}  ENTER opens  ESC ", .{p.filter()}) catch " ENTER opens  ESC " else " ENTER opens  TYPE to filter  ESC ";
    c.putStr(x0 + 3, y0 + h - 1, foot, theme.text_dim, theme.header_bg);
}

/// What a RECENT entry IS, in the words the FILES chapter already uses
/// for its own rows.
pub fn recentKind(path: []const u8) []const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".zon")) return "PROJECT";
    if (std.ascii.endsWithIgnoreCase(path, ".it")) return "IT SONG";
    return "SWM";
}

/// A file's folder with the home directory written `~` — the way the
/// file dialog and every shell prompt spell it.
pub fn tildeDir(path: []const u8, home: ?[]const u8, buf: []u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse return "";
    if (home) |hm| {
        if (hm.len > 0 and std.mem.startsWith(u8, dir, hm) and
            (dir.len == hm.len or std.fs.path.isSep(dir[hm.len])))
        {
            return std.fmt.bufPrint(buf, "~{s}", .{dir[hm.len..]}) catch dir;
        }
    }
    return dir;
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

/// SID TIMING's line: what the word on the switch means — and in a co-play
/// that plays, when a turn of it is heard (its tune moves as a whole, so that
/// is decided where it starts).
fn timingHint(st: *const hud.State, buf: []u8) []const u8 {
    if (st.swm != null and st.playing) return switch (st.rig.timing) {
        .exact => "SID-Wizard's own timing - turned now, it counts from the next start",
        .tight => "samples and SID hit together - turned now, it counts from the next start",
    };
    // the key that does it on every page, where the line holds it
    const k = st.key(.sid_timing);
    const with = switch (st.rig.timing) {
        .exact => std.fmt.bufPrint(buf, "SID-Wizard's own timing - ENTER turns it to TIGHT, {s} on every page", .{k}),
        .tight => std.fmt.bufPrint(buf, "samples and SID hit together (not in an exported .swm) - {s} turns it", .{k}),
    } catch "";
    if (k.len > 0 and with.len > 0 and with.len <= 80 - (X + 2)) return with;
    return switch (st.rig.timing) {
        .exact => "SID-Wizard's own timing - SHIFT+Left/Right or ENTER turns it to TIGHT",
        .tight => "samples and SID hit together, an exported .swm keeps SID-Wizard's timing",
    };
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

/// XXXIII — a RECENT row's line: the two keys FIRST (they are what the
/// line is for, and a narrow window cuts from the right), then the whole
/// path, `~` for home. ENTER on the session's own file is a RELOAD, and
/// the line says so rather than letting it look like a no-op.
fn recentHint(st: *const hud.State, buf: []u8) []const u8 {
    const i = widRec(@intFromEnum(focusedWid(st) orelse return "")) orelse return "";
    if (i >= st.recent.len) return "";
    const p = st.recent[i];
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = tildeDir(p, configm.homeDir(&hbuf), &dbuf);
    const keys = if (st.recent_cur == i)
        "open now: ENTER reloads it from disk, DEL takes it off the list"
    else
        "ENTER opens it, DEL takes it off the list (the file stays)";
    return std.fmt.bufPrint(buf, "{s}  -  {s}/{s}", .{ keys, dir, base(p) }) catch keys;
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
        .open => std.fmt.bufPrint(buf, "OPEN: a project, song, module, instrument or sample - 'o' here, {s} anywhere", .{st.key2(.open_file)}) catch "OPEN",
        .export_wav => "EXPORT WAV: render the song to a .wav - length, fade and stems next (^E)",
        .new => "NEW: a fresh untitled DUET - PCM channels + a SID chip, saves as .zon project",
        .new_it => "NEW IT: a fresh Impulse Tracker song - pure PCM, no chips, SAVE writes the .it",
        .new_swm => "NEW SW TUNE: pick .swm/.sws/.swt/.swq - 1-4 SIDs, 3-12 tracks, every W## empty",
        // XIII: what a SYN slot IS, in the one line the switch has —
        // and it names the price, because arming one takes four IT
        // columns away and that must never be a surprise
        .syn0, .syn1, .syn2, .syn3 => synHint(st, buf),
        .dusk0, .dusk1, .dusk2, .dusk3, .dusk4, .dusk5, .dusk6, .dusk7 => duskHint(st, buf),
        // XXXIII THE RECENT LIST: the button says where it goes, and a
        // row's line carries the FULL path its row had to cut
        .recent => if (st.recent.len == 0)
            "RECENT: nothing yet - a song you open or save is listed under FILES, newest first"
        else
            "RECENT: jump to the songs you opened or saved last - under FILES, newest first",
        .rec0, .rec1, .rec2, .rec3, .rec4, .rec5, .rec6, .rec7, .rec8, .rec9, .rec10, .rec11 => recentHint(st, buf),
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
            .swm => if (st.project != null)
                "SAVE writes the .zon project and its module"
            else
                std.fmt.bufPrint(buf, "SAVE writes the {s}, and ONLY it - " ++
                    "[SWM] is a compatibility mode", .{sessSwExt(st)}) catch null,
            .zon, .co => "SAVE writes the .zon project and its .it song (and the .swm, if changed)",
        },
        .save_as => switch (st.fileMode()) {
            .it => "SAVE AS: a new .it file ([IT] saves nothing else)",
            .swm => if (st.project != null)
                "SAVE AS: a new .zon project, its module beside it"
            else
                std.fmt.bufPrint(buf, "SAVE AS: a new {s} file", .{sessSwExt(st)}) catch null,
            .zon, .co => "SAVE AS: a new .zon project (and the .it song beside it)",
        },
        .save_as_duet => if (st.swm == null)
            (if (st.win_w >= 96)
                "SAVE AS DUET: a .zon project around this song - it keeps mixer, FX, IT CHANNELS, and takes DUST and DUSK"
            else
                "SAVE AS DUET: a .zon around this song - mixer, FX, DUST and DUSK")
        else if (st.win_w >= 96)
            "SAVE AS DUET: a .zon project around this module - it keeps the mixer, FX, PAN and QUALITY"
        else
            "SAVE AS DUET: a .zon around this module - it keeps mixer, FX, PAN, QUALITY",
        .save_swm_as => std.fmt.bufPrint(buf, "SAVE SWM AS: write the SID module to its own new {s} file", .{
            sessSwExt(st),
        }) catch null,
        // X.5: OPEN replaces, so this is the road into (and out of)
        // co-play — and the line says which way it goes right now
        .coplay => if (st.module != null and st.swm != null)
            (if (st.coplay_guest_it)
                "DROP IT: asks, then releases the PCM half - the module plays alone again"
            else
                "DROP SWM: asks, then releases the SID module - a plain IT song again")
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
        .timing => timingHint(st, buf),
        .pan0, .pan1, .pan2, .pan3 => if (fileOwnedChips(st) != null)
            "SHIFT+Left/Right nudges 5, SHIFT+Up/Down jumps a stop - a .swm stores no pan, DUET does"
        else
            "SHIFT+Left/Right nudges 5, SHIFT+Up/Down jumps a stop - this chip's place in the stereo field",
        .export_swm => "the SID columns become a real SID-Wizard module - the number of SID chips picks the format",
        .export_sid => if (st.swm != null)
            "EXPORT .SID: the module as a C64 music file, by Hermit's SID-Maker"
        else
            "EXPORT .SID: the SID columns as a C64 music file, by Hermit's SID-Maker",
        .keys => switch (st.layout) {
            .impulse => "KEYS: Impulse Tracker's - F5 F6 F7 play, F8 stop, F2 F3 F4 F11 F12 the pages",
            .sidwizard => "KEYS: SID-Wizard's - F1 F2 F3 play, F4 stop, F5 F6 F7 F8 the pages",
            .own => "KEYS: your own file, keys.zon - CTRL+K reads it again",
        },
        .popup => "POPUP: a page's name in big letters when you get there, ON or OFF",
        .pulse => "PULSE: the grid lights up as it plays - OFF, LINE (one row) or CHAR (all)",
        .scheme => std.fmt.bufPrint(
            buf,
            "{s} - SHIFT+Left/Right walks the schemes, kept for this machine",
            .{theme.SCHEMES[theme.active].blurb},
        ) catch "the screen's colours - kept on this machine, never in the song",
        // THE HONEST LINE (IX.3): below CH41 the count is a DISPLAY cap,
        // so a parked column with notes in it still sounds while nothing on
        // screen draws it. From CH41 up it is a switched-off slot's, and
        // silent (XXXV.7). Say so, permanently, on the page that owns the
        // number; the nudge receipt scrolls away and this does not.
        .it_chans => blk: {
            const m = st.module orelse
                break :blk "IT CHANNELS: PCM columns on the grid  -  SHIFT+Left/Right or type the number";
            const plays = m.channelsWithCells(st.rig.hiddenMask());
            const quiet = m.channelsWithCells(st.rig.silentMask());
            if (plays > 0 and quiet > 0) break :blk std.fmt.bufPrint(
                buf,
                "IT CHANNELS: columns on the grid  -  parked: {d} STILL PLAY, {d} silent",
                .{ plays, quiet },
            ) catch null;
            if (plays > 0) break :blk std.fmt.bufPrint(
                buf,
                "IT CHANNELS: columns on the grid  -  {d} parked channel{s} above it STILL PLAY",
                .{ plays, plural(plays) },
            ) catch null;
            if (quiet > 0) break :blk std.fmt.bufPrint(
                buf,
                "IT CHANNELS: PCM columns on the grid  -  {d} parked channel{s} above it: silent",
                .{ quiet, plural(quiet) },
            ) catch null;
            break :blk "IT CHANNELS: PCM columns on the grid  -  nothing above it holds a note";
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
        .speed => if (st.swm != null)
            "SPEED: ticks per row of the IT half  -  the SID tune keeps its own tempo"
        else if (hasSidHalf(st))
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
    drawSwitches(c, st, L, VAL_X + 38, fw);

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
/// The receipt of a lowered IT CHANNELS: EVERY hidden channel with notes, as the
/// field's own line counts them, not only the ones hidden last. Below CH41 they
/// play on (IX.3), from CH41 up they are a parked slot's, and silent (XXXV.7).
pub fn parkedReceipt(buf: []u8, module: ?*const itf.Module, rig: *const sidrig.Rig, before: u8) []const u8 {
    const plays = if (module) |m| m.channelsWithCells(rig.hiddenMask()) else 0;
    const quiet = if (module) |m| m.channelsWithCells(rig.silentMask()) else 0;
    const n = rig.it_channels;
    if (plays > 0 and quiet > 0) return std.fmt.bufPrint(buf, "IT CHANNELS {d} - parked: {d} still PLAY, {d} silent, the notes stay", .{ n, plays, quiet }) catch "parked";
    if (plays > 0) return std.fmt.bufPrint(buf, "IT CHANNELS {d} - {d} parked channel{s} still PLAY (raise it to see {s} again)", .{ n, plays, plural(plays), them(plays) }) catch "parked";
    if (quiet > 0) return std.fmt.bufPrint(buf, "IT CHANNELS {d} - {d} parked channel{s} silent, the notes stay", .{ n, quiet, plural(quiet) }) catch "parked";
    var rb: [16]u8 = undefined;
    const range = (if (n + 1 == before)
        std.fmt.bufPrint(&rb, "CH{d:0>2}", .{before})
    else
        std.fmt.bufPrint(&rb, "CH{d:0>2}-CH{d:0>2}", .{ n + 1, before })) catch "some";
    return std.fmt.bufPrint(buf, "IT CHANNELS {d} - {s} parked, all empty (raise it to get them back)", .{ n, range }) catch "parked";
}

fn them(n: usize) []const u8 {
    return if (n == 1) "it" else "them";
}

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

// THE CHAPTERS LAND IN ORDER, in both shapes and every chip count —
// and the page ends on the RECENT list, one row per entry (one line
// when the list is empty). Since XXXIII there is no height in this:
// the page is always the rich one, and a short window scrolls it.
test "layout: the chapters land in order, and the page ends on the RECENT list" {
    for ([_]Shape{ .duet, .swm }) |shape| {
        var chips: usize = 1;
        while (chips <= sidrig.MAX_SIDS) : (chips += 1) {
            for (0..N_RECENT + 1) |n| {
                const l = layoutInv(shape, chips, 0, invRows(shape, false), n);
                try tst.expect(l.song_rule.? < l.name);
                try tst.expect(l.verbs + 2 < l.setup_rule);
                try tst.expect(l.setup_rule < l.sids);
                try tst.expect(l.sids + chips + 1 < l.files_rule);
                try tst.expect(l.files_rule < l.files);
                // a breath under the inventory, then the list
                try tst.expectEqual(l.files + invRows(shape, false) + 1, l.recent);
                try tst.expectEqual(l.recent + @max(n, 1) - 1, l.last);
                if (shape == .duet) {
                    try tst.expect(l.name < l.author);
                    try tst.expect(l.author < l.nums);
                    try tst.expect(l.nums < l.verbs);
                }
            }
        }
    }
}

// m64's s40 and s60 asks, now ALWAYS kept (XXXIII retired the ladder
// that spent them on short windows): a blank above every chapter rule
// and one under it, and the SONG rule that makes the top block a
// chapter like the other two.
test "layout: every rule keeps its air - the page no longer degrades" {
    const l = layout(.duet, sidrig.MAX_SIDS);
    try tst.expectEqual(@as(?usize, hud.BODY_TOP + 1), l.song_rule);
    try tst.expectEqual(l.song_rule.? + 2, l.name); // rule, blank, NAME
    try tst.expectEqual(@as(usize, 2), l.sids - l.setup_rule);
    try tst.expectEqual(@as(usize, 2), l.files - l.files_rule);
    try tst.expectEqual(@as(usize, 1), l.verbs - (l.nums + 1)); // s40's breath
}

// The synth rows sit between the chips and FILES at EVERY height now —
// the 80x24 floor used to lose DUSK whole (XIV) and DUST's sentence
// (XIII); it scrolls instead.
test "layout: the synth rows clear FILES, and their counts are the shape's" {
    for (0..3) |syn| {
        for (0..4) |dusk| {
            const l = layoutInv(.duet, sidrig.MAX_SIDS, syn + dusk, 2, 0);
            try tst.expect(l.sids + 1 + sidrig.MAX_SIDS + syn + dusk < l.files_rule);
        }
    }
    // hud.State{} has no song: no synth rows at all (strict duet)
    var st = hud.State{};
    try tst.expectEqual(@as(usize, 0), synRows(&st));
    try tst.expectEqual(@as(usize, 0), duskRows(&st));
    // the [SWM] page lists two files, and the list after them
    const sw = layoutInv(.swm, 1, 0, invRows(.swm, true), 0);
    try tst.expectEqual(sw.files + 3, sw.recent);
}

// XXXIII THE SCROLL: on a window too short for the page, EVERY widget
// the cursor can stand on scrolls onto the screen when focused — never
// onto the header band and never under the ▸ hint — and the first row
// scrolls all the way home. Both forms, the 80x24 floor up.
test "XXXIII: followScroll puts every focusable row on screen at every height" {
    const gpa = tst.allocator;
    const m = try itf.Module.createEmpty(gpa, "t");
    defer m.deinit();
    const list = [_][]const u8{ "/a/one.zon", "/b/two.it", "/c/three.swm", "/d/four.zon", "/e/five.it", "/f/six.it", "/g/seven.zon", "/h/eight.it", "/i/nine.it", "/j/ten.zon", "/k/eleven.it", "/l/twelve.zon" };
    for ([_]bool{ true, false }) |is_duet| {
        var st = hud.State{};
        if (is_duet) st.module = m;
        st.recent = &list;
        st.proj_form = .{ .widgets = if (is_duet) &FORM_WIDGETS else &FORM_WIDGETS_SWM };
        st.proj_form.setHidden(hiddenMask(&st));
        var h: usize = 24;
        while (h <= 60) : (h += 1) {
            const L = layoutFor(&st);
            for (st.proj_form.widgets, 0..) |w, i| {
                if (st.proj_form.isHidden(i)) continue;
                st.proj_form.focus = i;
                followScroll(&st, h);
                const y = widY(&st, L, w.id);
                try tst.expect(st.proj_scroll <= maxScroll(&st, h));
                try tst.expect(y >= hud.BODY_TOP + st.proj_scroll); // under the header
                try tst.expect(y - st.proj_scroll <= h - BELOW); // above the ▸ hint
                if (w.row == 0) try tst.expectEqual(@as(usize, 0), st.proj_scroll);
            }
        }
        // a window tall enough for the whole page never scrolls
        const tall = layoutFor(&st).last + BELOW;
        st.proj_form.focus = st.proj_form.widgets.len - 1; // the last file
        followScroll(&st, tall);
        try tst.expectEqual(@as(usize, 0), st.proj_scroll);
    }
}

// XXXIII: `[ RECENT ]` lands the list near the top of the window — or
// as far as the page goes — and the list's rows past its length are
// not there for the cursor (the same hiding a parked chip's PAN gets).
test "XXXIII: RECENT scrolls to the list, and only listed rows are focusable" {
    var st = hud.State{};
    const two = [_][]const u8{ "/x/a.zon", "/y/b.it" };
    st.recent = &two;
    st.proj_form = .{ .widgets = &FORM_WIDGETS_SWM };
    const mask = hiddenMask(&st);
    for (FORM_WIDGETS_SWM, 0..) |w, i| {
        const r = widRec(w.id) orelse continue;
        try tst.expectEqual(r >= 2, (mask >> @intCast(i)) & 1 == 1);
    }
    scrollToRecent(&st, 24);
    const L = layoutFor(&st);
    try tst.expect(st.proj_scroll > 0);
    try tst.expect(L.recent >= hud.BODY_TOP + st.proj_scroll); // on screen ...
    try tst.expect(L.last - st.proj_scroll <= 24 - BELOW); // ... the whole list
    scrollToRecent(&st, 200); // a page that fits does not move
    try tst.expectEqual(@as(usize, 0), st.proj_scroll);
}

test "SAVE AS DUET has the seat under + CO-PLAY for a song that is one file, and nobody else" {
    const shown = struct {
        fn f(st: *hud.State, id: Wid) bool {
            for (st.proj_form.widgets, 0..) |w, i| if (w.id == @intFromEnum(id))
                return hiddenMask(st) >> @intCast(i) & 1 == 0;
            return false;
        }
    }.f;
    const m = try duet.it.format.Module.createEmpty(tst.allocator, "a");
    defer m.deinit();
    const sm = try duet.sid.swmod.createTemplate(tst.allocator, 1);
    defer sm.deinit();
    const Say = struct { it: bool, swm: bool, zon: bool = false, chip: bool = false, dusk: bool = false, duet: bool, sw: bool };
    for ([_]Say{
        .{ .it = true, .swm = false, .duet = true, .sw = false }, // a lone .it (XXXIV.5d)
        .{ .it = false, .swm = true, .duet = true, .sw = false }, // a lone module
        .{ .it = true, .swm = false, .zon = true, .duet = false, .sw = false }, // it has become one
        .{ .it = true, .swm = false, .chip = true, .duet = false, .sw = false }, // SAVE writes the project
        .{ .it = true, .swm = false, .dusk = true, .duet = false, .sw = false },
        .{ .it = true, .swm = true, .duet = false, .sw = true },
        .{ .it = false, .swm = true, .zon = true, .duet = false, .sw = true },
    }) |say| {
        var st = hud.State{};
        st.module = if (say.it) m else null;
        st.swm = if (say.swm) sm else null;
        st.project = if (say.zon) "a" else null;
        if (say.chip) try st.rig.setModel(0, .mos8580);
        if (say.dusk) try st.rig.setDusk(0, true);
        st.proj_form = .{ .widgets = if (say.it) &FORM_WIDGETS else &FORM_WIDGETS_SWM };
        try tst.expectEqual(say.duet, shown(&st, .save_as_duet));
        try tst.expectEqual(say.sw, shown(&st, .save_swm_as));
    }
}

test "EXPORT .SWM reads as the file that comes out, one format for each number of SIDs" {
    var st = hud.State{};
    for ([_][]const u8{ "EXPORT .SWM", "EXPORT .SWS", "EXPORT .SWT", "EXPORT .SWQ" }, 0..) |want, chip| {
        try st.rig.setModel(chip, .mos8580);
        var buf: [32]u8 = undefined;
        try tst.expectEqualStrings(want, swmButtonLabel(&st, &buf));
    }
}

test "EXPORT .SID is there for every song with a SID half, its line whole at 80 columns" {
    const m = try duet.it.format.Module.createEmpty(tst.allocator, "a");
    defer m.deinit();
    const sm = try duet.sid.swmod.createTemplate(tst.allocator, 1);
    defer sm.deinit();
    for ([_]struct { it: bool, swm: bool, chip: bool, there: bool }{
        .{ .it = true, .swm = false, .chip = false, .there = false }, // [IT]
        .{ .it = true, .swm = false, .chip = true, .there = true }, // [DUET]
        .{ .it = false, .swm = true, .chip = false, .there = true }, // [SWM]
        .{ .it = true, .swm = true, .chip = false, .there = true }, // [CO]
    }) |c| {
        var st = hud.State{};
        st.module = if (c.it) m else null;
        st.swm = if (c.swm) sm else null;
        if (c.chip) try st.rig.setModel(0, .mos8580);
        st.sid_mask = st.rig.sdMask();
        const form = if (c.it) &FORM_WIDGETS else &FORM_WIDGETS_SWM;
        st.proj_form = .{ .widgets = form, .focus = focusOf(form, .export_sid) };
        try tst.expectEqual(c.there, hiddenMask(&st) >> @intCast(st.proj_form.focus) & 1 == 0);
        // under + CO-PLAY and SAVE SWM AS
        const at = st.proj_form.focused();
        try tst.expectEqual(form[focusOf(form, .coplay)].col, at.col);
        try tst.expectEqual(form[focusOf(form, .export_wav)].row, at.row);
        var buf: [160]u8 = undefined;
        const says = fieldHint(&st, &buf).?;
        try tst.expect(std.mem.indexOf(u8, says, "Hermit's SID-Maker") != null);
        try tst.expect(says.len <= 80 - (X + 2));
    }
}

// XXXIII: the save row is a GRID with the rows around it — RECENT under
// OPEN, SAVE under NEW IT and over EXPORT .SWM — so UP and DOWN land
// where the eye points.
test "XXXIII: RECENT sits under OPEN, SAVE under NEW IT, EXPORT .SWM under SAVE" {
    const W = FORM_WIDGETS;
    const at = struct {
        fn f(id: Wid) widgets.FormWidget {
            return W[focusOf(&W, id)];
        }
    }.f;
    try tst.expectEqual(at(.open).col, at(.recent).col);
    try tst.expectEqual(at(.open).row + 1, at(.recent).row);
    try tst.expectEqual(at(.new_it).col, at(.save).col);
    try tst.expectEqual(at(.save).col, at(.export_swm).col);
    try tst.expectEqual(at(.new_swm).col, at(.save_as).col);
    // the walk: DOWN from OPEN is RECENT, DOWN from NEW IT is SAVE
    var f = widgets.Form{ .widgets = &W, .focus = focusOf(&W, .open) };
    _ = f.key(.down);
    try tst.expectEqual(@as(u8, @intFromEnum(Wid.recent)), f.focused().id);
    f.focus = focusOf(&W, .new_it);
    _ = f.key(.down);
    try tst.expectEqual(@as(u8, @intFromEnum(Wid.save)), f.focused().id);
    // the form still fits the 64-bit hidden mask
    try tst.expect(W.len <= 64);
}

test "XXXIII: a folder reads ~ for home, and the kind is the FILES chapter's word" {
    var buf: [256]u8 = undefined;
    try tst.expectEqualStrings("~/songs", tildeDir("/home/m/songs/a.zon", "/home/m", &buf));
    try tst.expectEqualStrings("~", tildeDir("/home/m/a.it", "/home/m", &buf));
    // a sibling that merely STARTS with the home's name is not home
    try tst.expectEqualStrings("/home/mx/songs", tildeDir("/home/mx/songs/a.it", "/home/m", &buf));
    try tst.expectEqualStrings("/srv", tildeDir("/srv/a.it", null, &buf));
    try tst.expectEqualStrings("PROJECT", recentKind("/a/b.zon"));
    try tst.expectEqualStrings("IT SONG", recentKind("/a/b.IT"));
    try tst.expectEqualStrings("SWM", recentKind("/a/b.sws"));
}

// The wordmark stands in the room the page has to SPARE — never in a
// row of facts, never on the hint line, and on a page that has to
// scroll never at all (XXXIII: the band is under the LAST row).
test "markBand: the wordmark's room clears both ends, and a scrolling page has none" {
    const l = layout(.duet, sidrig.MAX_SIDS);
    // the 80x24 floor cannot hold the page, so there is no spare room
    try tst.expect(l.last + BELOW > 24);
    for (0..MARK_RUNGS) |rung| try tst.expectEqual(@as(?@TypeOf(markBand(24, l, rung).?), null), markBand(24, l, rung));

    const rows = l.last + BELOW + 8;
    const band = markBand(rows, l, 0).?;
    try tst.expect(band.top > l.last); // clear of the last chapter
    try tst.expect(band.bot < rows - 2); // ... and of the ▸ hint
    try tst.expect(band.bot > band.top);
}

// THE LADDER (s63): every rung is roomier than the one before it, and
// none of them ever reaches a row of facts or the ▸ hint.
test "markBand: the rungs only ever spend AIR, and each gives more room" {
    const l = layout(.duet, sidrig.MAX_SIDS);
    var rows: usize = l.last + BELOW;
    while (rows <= 80) : (rows += 1) {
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

test "XXXV.8: the receipt of a lowered IT CHANNELS counts every hidden channel, as the field's line does" {
    const m = try itf.Module.createEmpty(tst.allocator, "a");
    defer m.deinit();
    const Say = struct { notes: []const usize, from: u8, to: u8, says: []const u8, line: []const u8 };
    const ten = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    for ([_]Say{
        // one hidden last, eight before it
        .{ .notes = &ten, .from = 2, .to = 1, .says = "IT CHANNELS 1 - 9 parked channels still PLAY (raise it to see them again)", .line = "9 parked channels above it STILL PLAY" },
        .{ .notes = &ten, .from = 10, .to = 9, .says = "IT CHANNELS 9 - 1 parked channel still PLAY (raise it to see it again)", .line = "1 parked channel above it STILL PLAY" },
        // CH02 is empty, and CH10 is not
        .{ .notes = &.{ 0, 9 }, .from = 2, .to = 1, .says = "IT CHANNELS 1 - 1 parked channel still PLAY (raise it to see it again)", .line = "1 parked channel above it STILL PLAY" },
        .{ .notes = &.{0}, .from = 4, .to = 3, .says = "IT CHANNELS 3 - CH04 parked, all empty (raise it to get them back)", .line = "nothing above it holds a note" },
        .{ .notes = &.{0}, .from = 9, .to = 3, .says = "IT CHANNELS 3 - CH04-CH09 parked, all empty (raise it to get them back)", .line = "nothing above it holds a note" },
        .{ .notes = &.{ 41, 43 }, .from = 42, .to = 41, .says = "IT CHANNELS 41 - 2 parked channels silent, the notes stay", .line = "2 parked channels above it: silent" },
        .{ .notes = &.{ 3, 4, 41, 43 }, .from = 2, .to = 1, .says = "IT CHANNELS 1 - parked: 2 still PLAY, 2 silent, the notes stay", .line = "parked: 2 STILL PLAY, 2 silent" },
    }) |say| {
        try m.materializePattern(0);
        for (m.patterns[0].cells) |*c| c.* = .{};
        for (say.notes) |ch| m.patterns[0].cells[ch].note = 60;
        var st = hud.State{ .module = m };
        st.rig = sidrig.Rig.init();
        try st.rig.setItChannels(say.to);
        var buf: [192]u8 = undefined;
        try tst.expectEqualStrings(say.says, parkedReceipt(&buf, m, &st.rig, say.from));
        st.proj_form = .{ .widgets = &FORM_WIDGETS };
        for (FORM_WIDGETS, 0..) |w, i| if (w.id == @intFromEnum(Wid.it_chans)) {
            st.proj_form.focus = i;
        };
        const shown = fieldHint(&st, &buf).?;
        try tst.expect(std.mem.endsWith(u8, shown, say.line));
        try tst.expect(std.mem.indexOf(u8, shown, "ALT+") == null);
    }
    // the most there can be, at 80 columns
    var most: [128]u8 = undefined;
    for (m.patterns[0].cells[0..64]) |*c| c.note = 60;
    var rig = sidrig.Rig.init();
    try rig.setItChannels(1);
    try tst.expect(parkedReceipt(&most, m, &rig, 64).len <= 78);
}

test "SID TIMING is there for a SID half beside samples and nowhere else, its lines whole at 80 columns" {
    const m = try itf.Module.createEmpty(tst.allocator, "a");
    defer m.deinit();
    const sm = try swmod.createTemplate(tst.allocator, 2);
    defer sm.deinit();
    const Say = struct { it: bool, swm: bool = false, chip: bool = false, dusk: bool = false, row: bool };
    for ([_]Say{
        .{ .it = true, .row = false }, // an .it, and a duet with every chip off
        .{ .it = true, .chip = true, .row = true },
        .{ .it = true, .chip = true, .dusk = true, .row = true },
        .{ .it = true, .dusk = true, .row = false },
        .{ .it = true, .swm = true, .row = true }, // a co-play
        .{ .it = false, .swm = true, .row = false }, // a lone module
    }) |say| {
        var st = hud.State{};
        st.rig = sidrig.Rig.init();
        st.module = if (say.it) m else null;
        st.swm = if (say.swm) sm else null;
        if (say.swm) st.rig = st.rig.adoptFileChips(2, .mos8580);
        if (say.chip) try st.rig.setModel(0, .mos8580);
        if (say.dusk) try st.rig.setDusk(0, true);
        st.proj_form = .{ .widgets = if (say.it) &FORM_WIDGETS else &FORM_WIDGETS_SWM };
        var shown = false;
        for (st.proj_form.widgets, 0..) |w, i| {
            if (w.id == @intFromEnum(Wid.timing)) shown = hiddenMask(&st) >> @intCast(i) & 1 == 0;
        }
        try tst.expectEqual(say.row, shown);
        // it stands under QUALITY and takes no row of its own
        const L = layoutFor(&st);
        const chips = fileOwnedChips(&st) orelse sidrig.MAX_SIDS;
        if (say.row) try tst.expectEqual(widY(&st, L, @intFromEnum(Wid.quality)) + 1, widY(&st, L, @intFromEnum(Wid.timing)));
        if (say.it and !say.swm)
            try tst.expectEqual(L.sids + chips + 1, widY(&st, L, @intFromEnum(Wid.syn0)));
        try tst.expect(L.sids + chips + 1 + synRows(&st) + duskRows(&st) < L.files_rule);
        for ([_]bool{ false, true }) |playing| for ([_]sidrig.Timing{ .exact, .tight }) |timing| {
            st.playing = playing;
            st.rig.timing = timing;
            // ... with the layout's key in it, with a long one and with none
            for ([_][]const u8{ "SHIFT+F12", "ALT+SHIFT+Q", "" }) |k| {
                const km = try keymap.loadSlice(tst.allocator, if (k.len == 0)
                    ".{ .sid_timing = \"none\" }"
                else if (k.len == 9) ".{}" else ".{ .sid_timing = \"alt+shift+q\" }");
                st.km = &km;
                defer st.km = null;
                var buf: [192]u8 = undefined;
                const says = timingHint(&st, &buf);
                try tst.expect(says.len > 0 and says.len <= 80 - (X + 2));
                if (k.len == 9 and !(say.swm and playing)) try tst.expect(std.mem.indexOf(u8, says, k) != null);
            }
        };
    }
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
// grid, DUSK5 directly under DUSK1. (The tight one-line rung the 80x24
// floor fell back to went with the ladder, XXXIII: that height scrolls.)
test "drawSids: DUSK's two rows share DUST's grid" {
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

test "COLOURS, KEYS, POPUP and PULSE stand under each other, the walk goes down them, and nothing is drawn over" {
    const m = try itf.Module.createEmpty(tst.allocator, "a");
    defer m.deinit();
    const sm = try swmod.createTemplate(tst.allocator, 1);
    defer sm.deinit();
    for ([_]bool{ true, false }) |it| {
        var st = hud.State{};
        st.rig = sidrig.Rig.init();
        st.module = if (it) m else null;
        st.swm = if (it) null else sm;
        const W: []const widgets.FormWidget = if (it) &FORM_WIDGETS else &FORM_WIDGETS_SWM;
        st.proj_form = .{ .widgets = W, .focus = focusOf(W, .scheme) };
        for ([_]Wid{ .keys, .popup, .pulse, .coplay }) |next| {
            _ = st.proj_form.key(.down);
            try tst.expectEqual(@intFromEnum(next), st.proj_form.focused().id);
        }
        st.proj_form.focus = focusOf(W, .pulse);
        for ([_]Wid{ .popup, .keys }) |next| {
            _ = st.proj_form.key(.up);
            try tst.expectEqual(@intFromEnum(next), st.proj_form.focused().id);
        }
        var buf: [160]u8 = undefined;
        for ([_]Wid{ .popup, .pulse }) |w| {
            st.proj_form.focus = focusOf(W, w);
            try tst.expect(fieldHint(&st, &buf).?.len <= 80 - (X + 2));
        }

        const L = layoutFor(&st);
        for (80..200) |w| {
            var c = try TextCanvas.init(tst.allocator, w, 60);
            defer c.deinit();
            for ([_]bool{ true, false }) |on| {
                st.big_name = on;
                c.clear();
                if (it) drawDuetBody(&c, &st, m, &buf, L) else drawSwmSong(&c, &st, &buf, L, null);
                const x = w - 1 - 14;
                const wide = !it or w >= 95;
                const px = if (wide) x else x - 24;
                const word = if (on) "[ ON         ]" else "[ OFF        ]";
                const ky = L.author + @as(usize, if (wide) 0 else 2);
                const py = L.nums + @as(usize, if (wide) 0 else 1);
                try tst.expect(rowHas(&c, ky, x - 8, "KEYS") and rowHas(&c, ky, x, "[ IMPULSE    ]"));
                try tst.expect(rowHas(&c, py, px - 8, "POPUP") and rowHas(&c, py, px, word));
                const lx = if (wide) x else x - 48;
                try tst.expect(rowHas(&c, L.nums + 1, lx - 8, "PULSE") and rowHas(&c, L.nums + 1, lx, "[ OFF        ]"));
                // the last number of the row is whole
                try tst.expect(if (it) rowHas(&c, L.nums, VAL_X + 49, "P-HOP") else rowHas(&c, L.nums, VAL_X + 23, "PHRASE LEN"));
            }
        }
    }
}
