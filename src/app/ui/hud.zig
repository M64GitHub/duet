//! HUD — header/info bar, channel header, pattern grid (with horizontal
//! channel scrolling), playhead, footer, and the pixel/glow backdrop.
//!
//! Without a module an empty 64-row pattern is shown (a fresh song).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const exportedit = @import("exportedit.zig");
const bounceedit = @import("bounceedit.zig");
const sheetedit = @import("sheetedit.zig");
const pcmedit = @import("pcmedit.zig");
const question = @import("question.zig");
const welcomem = @import("welcome.zig");
const slotmove = @import("slotmove.zig");
const savednote = @import("savednote.zig");
const rescueask = @import("rescueask.zig");
const movy = @import("movy");
const theme = @import("theme.zig");
const motion = @import("motion.zig");
const whereami = @import("whereami.zig");
const itf = duet.it.format;
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const swhy = duet.sid.swhybrid;
const gridm = duet.grid; // XXIII.d THE GRID SPELLING — the library spells a cell, the app colours it
const sidrig = duet.sid.rig;
const proj_mod = duet.project;
const undo = @import("../undo.zig");
const dsp = duet.audio.dsp;
const mixedit = @import("mixedit.zig");
const fxedit = @import("fxedit.zig"); // THE SEND FX (M32) — the console's twin
const widgets = @import("widgets.zig");
const patedit = @import("patedit.zig");
const patsel = @import("patsel.zig"); // THE MARK (XII)
const patchpick = @import("patchpick.zig"); // XXXV.3 THE PICKED PATCH: what a typed DUST or DUSK note says
const opspick = @import("opspick.zig"); // ... and its ops picker (XII.3)
const clipfile = @import("../clipfile.zig"); // XXXIV.3 ONE CLIPBOARD: the header an item wears, its history
const clipitem = @import("../clipitem.zig"); // ... and what a ring is called
const tabclip = @import("tabclip.zig"); // XXXIV.3c: the one table of a SID instrument the cursor is in
const seqpick = @import("seqpick.zig");
const recentpick = @import("recentpick.zig"); // the SWM orderlist's kind picker (s72)
const kb_mod = @import("keymap.zig"); // the LIVE layout: the picker prints real keys
const dustm = duet.sid.dust; // DUST (XIII) — the patch bank's shapes
const dustedit = @import("dustedit.zig"); // ... and its faces (XIII.b)
const duskm = duet.sid.dusk; // DUSK (XIV) — the K## bank's shapes
const duskedit = @import("duskedit.zig"); // ... and its faces (XIV.a)
const swiedit = @import("swiedit.zig");
const smpedit = @import("smpedit.zig");
const chordedit = @import("chordedit.zig");
const tempoedit = @import("tempoedit.zig");
const version = duet.version;
const fxpick = @import("fxpick.zig");
const insimport = @import("insimport.zig");
const savereport = @import("savereport.zig");
const fxacross = @import("fxacross.zig");
const insedit = @import("insedit.zig");
const ordedit = @import("ordedit.zig");
const screens = @import("screens.zig");
const insview = @import("insview.zig"); // XVIII.i: THE LARGE BAND asks the page's face what it uses
const TextCanvas = @import("canvas.zig").TextCanvas;
const Rgb = theme.Rgb;

/// THE SCREEN LIST lives in screens.zig — a movy-free reducer with its
/// own tests (the navigation model is rules, not drawing). These are the
/// names the rest of the UI has always used.
pub const Page = screens.Page;

/// THE RACK'S SECTIONS (M27). One kind per page: IT instruments, IT
/// samples, the duet's free SID pool, the SWM's own bank.
/// XIII.b — `.dust` is the fifth: D01..D20, the patch bank, shown only
/// while a slot is armed (DESIGN-DUST §6.1 — wherever the editor exists,
/// an instance exists). It lives ABOVE `insCount()` in the rack's index
/// space, which is what keeps every instrument road below it (`swiSel`,
/// the stamps, the jam pool) reading exactly as it did: a D## index is
/// not an instrument, and every one of those asks that question already.
/// XIV — `.dusk` is the sixth: K01..K20, DUSK's own bank, shown only
/// while a DUSK slot is armed (the same law as D##, one synth over).
pub const RackSec = enum { iti, smp, pool, bank, dust, dusk };
pub const RACK_SECS: usize = 6;
/// The cycle TAB walks, in the rack's own top-to-bottom order.
pub const RACK_SEC_ORDER = [RACK_SECS]RackSec{ .iti, .smp, .pool, .bank, .dust, .dusk };
/// The three-character name a receipt or a card calls a section by —
/// one string, because the status line, the rack's own title and the
/// button card were writing it three times.
pub fn secTag(sec: RackSec) []const u8 {
    return switch (sec) {
        .iti => "I##",
        .smp => "P##",
        .pool => "S##",
        .bank => "W##",
        .dust => "D##",
        .dusk => "K##",
    };
}

pub const FileMode = screens.FileMode;
pub const Arms = screens.Arms;
pub const deriveFileMode = screens.deriveFileMode;
pub const SCREEN_ROWS = screens.ROWS;
pub const WORK_ROW = screens.WORK_ROW;
pub const SONG_ROW = screens.SONG_ROW;
pub const canonicalCell = screens.cellOf;

pub const pageTitle = screens.title;

/// Pattern-grid pulse mode (PULSE on the PROJECT page, GRID PULSE in CTRL+P):
/// OFF = the grid stands still, and that is where it starts; LINE = nothing
/// but the playhead line, its note-flash slabs lighting it as the song
/// plays (m64's distraction-free mode); CHAR = the rasterbar in
/// CHARACTER cells: the band around the playhead lit across its full
/// rows, empty cells included, and each note's flash a slab on its own
/// row (m64's C64 mode — all colour character-sized). s167 took the
/// ring from seven to three by his word ("too many modes are
/// confusing"): FULL and CLIPPED were pixel light the opaque grid hides,
/// HALO and PAPER two more ways of saying what CHAR says.
pub const Pulse = enum {
    off,
    line,
    char,

    pub fn label(self: Pulse) []const u8 {
        return switch (self) {
            .off => "OFF",
            .line => "LINE",
            .char => "CHAR",
        };
    }

    /// The next one of the ring, or the one before.
    pub fn step(self: Pulse, dir: i2) Pulse {
        const n = std.meta.fields(Pulse).len;
        return @enumFromInt((@intFromEnum(self) + if (dir > 0) @as(usize, 1) else n - 1) % n);
    }
};

/// The visualizer screen's modes; LEFT/RIGHT cycle them there.
pub const Viz = enum {
    vu,
    spectrum,
    duo,
    scope,
    copper,
    plasma,

    pub fn title(v: Viz) []const u8 {
        return switch (v) {
            .vu => "VU BARS",
            .spectrum => "SPECTRUM",
            .duo => "DUO",
            .scope => "SCOPE",
            .copper => "COPPER",
            .plasma => "PLASMA",
        };
    }
};

/// The modes LEFT/RIGHT actually cycle (and the selector shows). DUO
/// and COPPER are PARKED for a later refinement pass — add them back
/// here when their time comes; `--viz duo|copper` still renders them
/// headless meanwhile.
pub const VIZ_ENABLED = [_]Viz{ .vu, .spectrum, .scope, .plasma };

/// chan_flash_row: no flash is lit on this column right now.
pub const NO_FLASH_ROW: u16 = 0xFFFF;

// ---- note-flash envelope (m64's tuning knobs, 60 fps) --------------
// A note lights its column at FLASH_PEAK, HOLDS there, then decays by
// FLASH_DECAY per frame until it drops under the 0.03 draw threshold.
// Total visible time = HOLD + ln(0.03/PEAK)/ln(DECAY) frames:
//   hold 5 + decay 0.80 = ~19 frames = 0.32 s  (the default)
//   hold 0 + decay 0.80 = ~14 frames = 0.23 s  (the old instant spike)
//   hold 8 + decay 0.88 = ~35 frames = 0.58 s  (long, lingering)
// Keep the total under a row gap or flashes run into each other: at
// speed 6 / 125 BPM a row is 0.12 s, so a note every 4 rows = 0.48 s.
pub const FLASH_PEAK: f32 = 1.0;
pub const FLASH_HOLD_FRAMES: u8 = 5;
pub const FLASH_DECAY: f32 = 0.80;
pub const FLASH_MIN: f32 = 0.03; // below this nothing is drawn

/// VU/SPECTRUM bar rendering variants (UP/DOWN cycle them there):
/// clean = scanline-exempt smooth fills, scan = the CRT stripes ride
/// the fills, gap = LED-segmented cells. The other modes own their look.
pub const BarStyle = enum { clean, scan, gap };

/// What the pattern page shows when an IT song and a SWM are co-loaded:
/// the IT grid, the UNITY grid (IT channels + the 3 SW tracks side by
/// side, cut at the IT pattern length — one visual playhead while the
/// songs run in row-lockstep), the POLY grid (unity extended to the
/// LONGEST pattern: shorter blocks wrap at their own length, laps
/// marked, so a longer SWM pattern is never cut off — m64's wrap
/// insight: "IT row for unified row r" is r mod it_len, no song info
/// needed), or the pure SWM 3-track grid. 'v' cycles; playback is
/// identical in all views (the view never changes transport semantics).
pub const Grid = enum { it, unity, poly, swm };

/// HOW WIDE A CHANNEL IS (m64, session 19): the full IT face, or a
/// narrowed one that keeps only the fields you are actually reading.
/// Orthogonal to everything else about the view — SPLIT still pins, the
/// grid cycle still cycles, the columns just get thinner — so it is its
/// own key (^W) and not another stop on someone else's cycle.
///
/// A width is CONTENT + GAP, and the gap is what keeps two columns from
/// reading as one word: the note-only face is 3 + 2 rather than 3 + 1,
/// because "C-5 C-6 C-5" needs the air and the CH01/1:1 headers above it
/// are four characters wide.
pub const ColView = enum {
    full, // C-5 01 v64 A08
    note_ins, // C-5 01
    note, // C-5

    pub fn width(self: ColView) usize {
        return switch (self) {
            .full => CHAN_W,
            .note_ins => 7,
            .note => 5,
        };
    }

    /// How many of the column kind's fields are DRAWN — and therefore
    /// how many the cursor stops on. The field walk is not a separate
    /// setting: you can only edit what you can see.
    pub fn fieldCap(self: ColView) usize {
        return switch (self) {
            .full => 5,
            .note_ins => 2,
            .note => 1,
        };
    }

    pub fn next(self: ColView) ColView {
        return switch (self) {
            .full => .note_ins,
            .note_ins => .note,
            .note => .full,
        };
    }

    pub fn label(self: ColView) []const u8 {
        return switch (self) {
            .full => "FULL",
            .note_ins => "NOTE+INS",
            .note => "NOTE",
        };
    }
};

/// Which half of the instruments page owns the cursor.
/// `.chords` (IV.4): the chord table zone — reached by walking RIGHT
/// off the FILTER table (the fifth stop) or ENTER on the header's
/// CHORD field; ESC and LEFT-at-the-edge walk back. One focus, two
/// presentations (s39): wide windows keep the tables and light THE
/// CHORD COLUMN beside FILTER, narrow ones flip the zone to the FACE.
pub const InsFocus = enum { rack, editor, chords };

/// The SWM song face's selector-line stops, left to right: the subtune
/// picker, the [+ SUBTUNE] button, and (s80) the subtune's TEMPO field.
pub const SubStop = enum { pick, btn, tempo };

/// The two-press confirm window: 2 s at 60 fps. Arm deadline and pink
/// message share it exactly — see setStatusImportant.
pub const CONFIRM_FRAMES: u64 = 120;

/// "no live envelope position" — pairs with player.ENV_POS_NONE (the
/// UI stays movy-free of player imports; the two constants must agree).
pub const ENV_DOT_NONE: u32 = 0xFFFF_FFFF;

/// XVIII THE SCOPE's band, in ROWS. The arithmetic lives here and not
/// in `oscview` because the PIXEL passes need it too — the pattern
/// grid's pulse layer and the sample editor's waveform are laid out
/// from a height, and if they read the full screen while the text pass
/// read the short one, the glow lands under the band (m64 caught
/// exactly that on the playhead). One answer, three readers.
pub const OSC_BAND_TALL: usize = 9;
pub const OSC_BAND_SHORT: usize = 7;
/// added for a DUST/DUSK source: a label row and two rows of tracks
pub const OSC_MOD_ROWS: usize = 3;
/// below this many content rows the band would leave no editor at all
pub const OSC_MIN_CONTENT: usize = 12;

/// XVIII THE SCOPE — the source the panel is showing. `kind`/`idx`
/// are the probe's own word (audio/tap.zig); the two little strings
/// are what the reader sees, filled where the source is resolved so
/// the drawing code never has to look a rack entry up again.
pub const OscSrc = struct {
    pub const Kind = enum { none, pcm_jam, it_chan, sid_chip, dust_slot, dusk_slot };
    kind: Kind = .none,
    idx: u8 = 0,
    name_buf: [28]u8 = @splat(0),
    name_n: u8 = 0,
    where_buf: [12]u8 = @splat(0),
    where_n: u8 = 0,

    pub fn name(self: *const OscSrc) []const u8 {
        return self.name_buf[0..self.name_n];
    }
    pub fn where(self: *const OscSrc) []const u8 {
        return self.where_buf[0..self.where_n];
    }
    pub fn setName(self: *OscSrc, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_n = @intCast(n);
    }
    pub fn setWhere(self: *OscSrc, s: []const u8) void {
        const n = @min(s.len, self.where_buf.len);
        @memcpy(self.where_buf[0..n], s[0..n]);
        self.where_n = @intCast(n);
    }
    pub fn eql(self: *const OscSrc, o: *const OscSrc) bool {
        return self.kind == o.kind and self.idx == o.idx;
    }
};

pub const State = struct {
    module: ?*const itf.Module = null,
    swm: ?*const swmod.SwModule = null,
    module_path: ?[]const u8 = null,
    swm_path: ?[]const u8 = null,
    /// The open project's NAME (the `.zon`'s own `.name`; "" when it
    /// spelled none) — null when no `.zon` is open, which is what the
    /// file mode asks. XXI.b: a label off the Song, not the reader's
    /// struct (that one dies at open).
    project: ?[]const u8 = null,
    pattern_idx: usize = 0,
    /// THE ADDRESS SPACE: how many pattern numbers this song HAS (M27
    /// — `itf.PATTERNS_MAX` / `swmod.PATTERNS_CAP`). Every clamp, hop
    /// and `^G` bound reads this; every slot in it is reachable and
    /// editable, and most of them are empty.
    n_patterns: usize = 1, // fresh empty song
    /// ... and how many hold CONTENT — the highest non-blank + 1. This
    /// is the number the `PAT xx/yy` chip and the browse receipt show,
    /// the way schism's pattern editor shows `csf_get_num_patterns`:
    /// the space is what you can reach, the count is what your song is.
    pat_used: usize = 1,
    n_rows: usize = 64,
    used_chans: usize = 8,
    chan_scroll: usize = 0, // first visible COLUMN (see State.colChan)
    cursor_row: usize = 0,
    cursor_chan: usize = 0,
    /// THE ZONE JUMP's memory (IX.4): the last COLUMN the cursor stood
    /// on inside each zone, so ALT+LEFT/RIGHT reads as a toggle back to
    /// where you were and not as a reset to the zone's first column. A
    /// remembered index the zone no longer holds is dropped by
    /// `screens.zoneJump` — IT CHANNELS can move under it.
    zone_home: [screens.MAX_ZONES]usize = @splat(0),
    /// ... and the console's own, because it is a different list with a
    /// different cursor (and three zones instead of two).
    mix_zone_home: [screens.MAX_ZONES]usize = @splat(0),
    /// ... and the SEND FX page's, for the same reason again (M32).
    /// ... the FX faces' own — cleared when TAB crosses between them,
    /// because the two faces number different things and a home from
    /// one is a nonsense column in the other
    fx_zone_home: [screens.MAX_ZONES]usize = @splat(0),
    // ---- THE MIXER (M17/I.3b) — the console's view state + mirrors.
    // The room/glance mirrors are copies of the Session's truth
    // (syncStateContent + the two headless dump builders — GOTCHAS:
    // a dump builds its OWN State, set them in all three places);
    // the meter levels are UI-decayed from the audio-side atomics.
    mix_cur: mixedit.Cursor = .{},
    mix_scroll: usize = 0, // first visible strip of the SCROLL region
    mix_room: dsp.Room = .{},
    /// M33 — the GRID's sends, snapshotted beside the room they ride
    /// over. The console draws what is PLAYING, in the DUET colour, so
    /// a knob the pattern is moving still says the truth about itself.
    mix_auto: dsp.fx.Auto = .{},
    mix_sid_mute: u16 = 0,
    /// The strip glances: 0 = IT-SUM, 1..4 = the chips, 5..8 = DUST's
    /// four slots (XIII.b+ — `mixedit.synStripIndex`), 9..16 = DUSK's
    /// eight (XIV.b+ — `duskStripIndex`; index 16 is why the solo mask
    /// below outgrew u16).
    mix_strip_mute: [mixedit.N_STRIP_GLANCES]bool = @splat(false),
    mix_solo_chans: u64 = 0,
    mix_solo_strips: u32 = 0,
    /// ... and the SOLO by VOICE (bit chip*3+voice, `sid_mute`'s
    /// index): how an SW-TRACK column solos, since a file-owned chip
    /// binds no pattern channel for `mix_solo_chans` to name (s118).
    mix_solo_voices: u16 = 0,
    mix_chip_pan: [4]i8 = @splat(0),
    mix_sum_level: f32 = 0,
    mix_chip_level: [4]f32 = @splat(0),
    mix_chip_env: [4][3]f32 = @splat(@splat(0)),
    /// ... and the SYN strips' pair: the slot's own peak (post-fader,
    /// pre-pan) over the loudest of its three ADSR counters.
    mix_syn_level: [4]f32 = @splat(0),
    mix_syn_env: [4]f32 = @splat(0),
    /// The DUSK strips' pair (XIV.b+): peak post-fader pre-balance,
    /// and the software ladder's loudest live instance.
    mix_dusk_level: [8]f32 = @splat(0),
    mix_dusk_env: [8]f32 = @splat(0),
    mix_ch_level: [64]f32 = @splat(0),
    mix_master_l: f32 = 0,
    mix_master_r: f32 = 0,
    mix_clip: bool = false,
    mix_clip_until: u64 = 0,
    /// The DYN tower's GR meters (I.3e): gain reduction in dB, decayed
    /// UI-side off the master chain's gr_pub atomics.
    mix_gr_comp: f32 = 0,
    mix_gr_lim: f32 = 0,
    // ---- THE SEND FX (M32) — the console's second face. The sends and
    // the unit knobs live in `mix_room` (they are room facts like every
    // other console knob); what is here is the page's own view state
    // and the meters the rack publishes.
    fx_cur: fxedit.Cursor = .{},
    fx_scroll: usize = 0,
    /// ... and the SETTINGS face's own pair (XI.2): the two faces hold
    /// different things, so one cursor between them would land the
    /// column you left on a row that is not there.
    fxset_cur: fxedit.Cursor = .{},
    fxset_scroll: usize = 0,
    /// which FX face this is — TAB walks it (the sends, the settings,
    /// then out)
    fx_face: u8 = 0,
    /// per unit: what the sends deliver, and what comes back
    fx_in_level: [4]f32 = @splat(0),
    fx_ret_level: [4]f32 = @splat(0),
    /// the ECHO's resolved time at the live tempo, in ms — a number has
    /// to say what it is relative to (s64), and "3 rows" only means
    /// something against a speed and a tempo
    fx_time_ms: u32 = 0,
    /// THE RETURN STRIPS' three glances (XI.2), none of them saved:
    /// which returns are soloed (0 = the whole mix), which are muted,
    /// and what each unit's bar is showing — its IN or its return.
    fx_solo: [4]bool = @splat(false),
    fx_ret_mute: [4]bool = @splat(false),
    fx_meter_out: [4]bool = @splat(true),
    // the editor (1f): the cursor's FIELD within the channel (index
    // into patedit.fields for the channel's kind), EDIT-first mode
    // (SPACE toggles JAM — m64's SW deviation), the reducer state,
    // and the per-KIND last-selected rack entries (what note entry
    // stamps into the ins column; ;/' and the rack feed them)
    cursor_field: usize = 0,
    /// THE CH-HOP (m64, session 19; four by default from IX.6, ONE again
    /// since s177 with the fresh grid back at four columns): how many
    /// channels Ctrl+Left/Right jumps on the pattern page. 1 is a channel
    /// at a time — in EDIT mode against the bare arrows' field at a time,
    /// in JAM mode the same as the arrows; a song whose drums live in
    /// pairs wants 2, a duet stepping chip by chip wants 3, and four
    /// crosses a sixteen-column grid in four presses.
    /// It rides in the PROJECT, because the stride that fits a song is a
    /// property of that song's layout, not of the machine.
    chan_hop: u8 = proj_mod.DEFAULT_CHAN_HOP,
    /// THE PATTERN HOP: patterns per Ctrl+'+'/Ctrl+'-'. The CH-HOP's twin
    /// — same reasoning, one axis over.
    pat_hop: u8 = 4,
    edit_mode: bool = true,
    ed: patedit.Editor = .{},
    /// THE MARK (XII) — the block, in the grid's COLUMN space (the same
    /// space the field walker steps, not channel numbers: the SD block
    /// parks at a fixed home far from the PCM channels, so only columns
    /// are contiguous on screen).
    sel: patsel.Sel = .{},
    /// ... and what ALT+P would paste, for the header chip: the header of
    /// the clipboard's current item, whichever DUET copied it (XXXIV.3).
    /// main.zig's `clipWatch` refreshes it, twice within half a second.
    clip: ?clipfile.Header = null,
    /// The item the chip has looked at; the watch reads a file only when
    /// this changes.
    clip_id: u64 = 0,
    /// THE CLIPBOARD'S HISTORY (Alt-Shift-P) and its frozen list.
    hist_popup: bool = false,
    hist: clipfile.History = .{},
    /// The LIVE layout (`buildKeyHint` points it): a receipt or a chip that
    /// names a key reads it here, never from a string.
    km: ?*const kb_mod.Keymap = null,
    /// THE OPS PICKER's popup (^P: XII.3 on the grid, XXXIV.2 on an
    /// instrument) and its cursor.
    ops_popup: bool = false,
    ops: opspick.State = .{},
    /// THE SEQUENCE KIND PICKER's (s72), on the SWM song face.
    seq_popup: bool = false,
    seq_pick: seqpick.State = .{},
    /// CTRL+P on the PROJECT page: the recent files
    recent_popup: bool = false,
    recent_pick: recentpick.State = .{},
    /// The key layout in use, and KEYS' wish for the next one: -1, +1, 0 = none.
    /// The loop has the layout and the config, the page has neither.
    layout: kb_mod.Layout = .impulse,
    layout_step: i2 = 0,
    /// THE NUMBER IN HAND, a rack index for each list: the last I## and the
    /// last P## apart (XXXIV.5d), because only one of the two is what a cell
    /// names, and a look at the other list must change nothing (`pcmHand`).
    last_ins_sel: ?usize = null,
    last_smp_sel: ?usize = null,
    last_sid_sel: ?usize = null,
    last_swm_sel: ?usize = null, // W## — the SWM-cell stamp namespace
    blink_on: bool = true,
    kitty: bool = false,
    /// DUET is a window of its own (duet-gui), and which keys that window keeps
    /// for itself (frontend/sdl.zig). A terminal has its own; so has a dump.
    window: enum { none, mac, pc } = .none,
    audio_rate: u32 = 0,
    /// THE CPU METER (s64, m64's ask): the audio callback's smoothed
    /// load, in whole percent, refreshed once a frame from
    /// `audio.load`. Three digits is the whole budget on the title bar
    /// — `audio/load.zig` clamps it there and explains why the number
    /// is callback load and not process CPU.
    cpu_pct: u16 = 0,
    frame_no: u64 = 0,
    // playback view state (mirrored from the player snapshot each frame)
    playing: bool = false,
    follow: bool = true,
    play_order: usize = 0,
    play_row: usize = 0,
    play_pattern: usize = 0,
    live_speed: usize = 6, // the RUNNING clock (Axx/Txx breathe here);
    live_tempo: usize = 125, // stopped, the header shows module defaults
    play_secs: usize = 0, // transport clock for the pink footer time
    /// What the header's `SUBT n/m` chip names: the PLAYING subtune
    /// while the transport runs (track 0; seq jumps move it), and the
    /// SELECTED one while it does not — since s77 the selector is where
    /// playback starts, so a chip reading 1 beside a selector reading 3
    /// would be naming a subtune nothing is about to play.
    swm_subtune: usize = 0,
    /// The raw `subtune_pub`, kept only to spot the EDGE — a `U##` jump
    /// takes the order face with it, and "the pub changed" is not a
    /// question `swm_subtune` can answer any more.
    swm_sub_pub: u8 = 0,
    /// Are the tracks in DIFFERENT subtunes right now? A `$FF $8x` moves
    /// one track's orderlist, so this is possible — and while it holds,
    /// the matrix (which draws one subtune's lists) cannot show the
    /// truth. It stops following and says so instead.
    swm_split: bool = false,
    /// THE SCREEN LIST cursor: the rung, plus the sticky half of the
    /// work rung. Home = PATTERN. (screens.zig owns the rules.)
    nav: screens.Cursor = .{},
    help_open: bool = false, // '?' popup over the current screen
    help_page: u8 = 0, // multipage help: 0 = GLOBAL, then one per view
    help_scroll: usize = 0, // rows scrolled inside a page that overruns
    /// THE SONG SCREEN's cursor — order-list row, channel-table row and
    /// field, and which panel of the two it is in (ordedit.zig owns the
    /// walk). One cursor, two panels, LEFT/RIGHT across the seam.
    song: ordedit.Cursor = .{},
    // M9 authoring: the project cockpit's form + session mirrors
    proj_form: widgets.Form = .{ .widgets = &.{} }, // main.zig sets the table
    author: []const u8 = "", // points at the Session's author buffer
    dirty: bool = false, // unsaved changes ('*' markers)
    /// THE QUESTION BEFORE A SONG GOES AWAY (XXXIV.2d2): it stands in front
    /// of everything, and every key is its own while it does.
    ask: ?question.Question = null,
    /// ... and what waits for a SAVE that was its answer: it goes on when the
    /// song IS saved (a save dialog may stand in between), or not at all.
    then: ?question.Next = null,
    /// THE NOTE AFTER A SAVE of a lone module (XXXIV.2h). It takes the keys
    /// until it is read; `ask` can stand in front of it.
    note: ?savednote.Note = null,
    /// THE OFFER at a start (XXXIV.2g): what a DUET that died left behind. It
    /// takes the keys while it is `offerUp`.
    offer: ?rescueask.Offer = null,
    /// THE WELCOME, once at the first start and from `^P` on the PROJECT page.
    welcome: ?welcomem.Welcome = null,
    /// MOVE TO ... (XXXIV.4), from `^P` on an instrument. It takes the keys.
    move: ?slotmove.Move = null,
    /// The key that answered is still held down: its repeats are not meant
    /// for what stood behind.
    ask_hold: bool = false,
    /// The session ends after this frame.
    quit: bool = false,
    // a two-press confirm is armed while frame_no < *_until — the SAME
    // deadline its pink message carries, so the arm can never outlive
    // what the user sees (m64's ESC ambush: message gone, arm alive)
    /// The cockpit's 1:1 SEED OFFER (I.2d): armed when the SOUNDS
    /// switch lands on INSTRUMENTS with zero I## and samples to seed
    /// from; ENTER inside the window makes one I## per P##. An INTENT
    /// gate rather than a safety one — nothing is at risk; the offer
    /// must simply never create data off the press that merely flipped
    /// the mode.
    confirm_seed_until: u64 = 0,
    /// THE ENVELOPE DOT (I.2e): the selected I##'s LIVE envelope
    /// positions (0 vol, 1 pan, 2 pitch), mirrored each frame from the
    /// player's `env_pos_pub` atomics — jam a note on the ins page and
    /// the dot rides the curve. ENV_DOT_NONE = no dot (headless dumps
    /// have no player and stay there; the --shot twin synthesizes one).
    env_dot: [3]u32 = @splat(ENV_DOT_NONE),
    env_dot_watch: u8 = 0, // the I## last watched — a change clears the pubs
    // THE UNDO HISTORY POPUP (^U, session 23). The store lives in the
    // Session — this is the VIEW of it, refilled each frame for the
    // scope under the cursor, so a headless dump can fill it too.
    undo_popup: bool = false,
    /// THE BOUNCE (M18): ^E / the cockpit button. Fully modal; the
    /// reducer state (form, run mirror, receipt) lives in `exp`.
    export_popup: bool = false,
    exp: exportedit.State = .{},
    /// M39 THE BLOCK BOUNCE: ^B's popup on the pattern page
    bounce_popup: bool = false,
    bnc: bounceedit.State = .{},
    /// XXXI THE WAV SHEET: [SHEET]'s popup on the instruments page
    sheet_popup: bool = false,
    sht: sheetedit.State = .{},
    // ---- XVIII THE SCOPE -------------------------------------------
    //
    // ALT+O SHOWS IT AND HIDES IT — one key, one fact, no waiting. It
    // began as an ARM that a note revealed (the panel would appear
    // when there was something to see), and m64 threw that out on
    // first contact: *"practically - this is not so good user
    // experience"*. A view you asked for should be there when you ask,
    // and the instruments page gets an [OSC] button saying the same
    // thing on screen. ESC still closes it, because it is a layer.
    //
    // In between it is a PANEL and not a popup: it takes no key but
    // ESC, so the cursor stays in the editor and SHIFT+arrows keeps
    // dialing while the beam runs.
    /// is the band on screen?
    /// XXVIII B1 THE ORDER RAIL folded away (ALT+R; config.zon keeps it)
    rail_folded: bool = false,
    /// POPUP on the PROJECT page: the big name of a page (config.zon keeps it)
    big_name: bool = true,
    osc_open: bool = false,
    /// XVIII.i THE LARGE BAND (s141): ALT+O's SECOND press. The band
    /// takes every row the page's face does not use — half the screen
    /// where the face fills whatever it is given (the grid, a card),
    /// more over an S## whose tables end early (m64's demo: a
    /// SID-Wizard instrument dialed under a scope that fills the rest
    /// of a 53-row window). Never saved: a fresh open is the normal
    /// band, and the third press or ESC closes from either size.
    osc_large: bool = false,
    /// XVIII.j THE HELD SCALE (s142): ALT+O's THIRD press, on the
    /// large band. The vertical scale stops following the sound: the
    /// reader (oscview.OscState) keeps the last note's peak as the
    /// level that fills the band, so a release, a filter closing and a
    /// volume table read at their true relative size, and a louder
    /// note clips at the band's edges the way a real scope's does.
    /// Never saved; the fourth press or ESC closes. Implies `osc_large`.
    osc_hold: bool = false,
    /// the level the held scale was taken from, 0..1 — the readout's
    /// `HOLD -28.3 dBFS`; 0 while the scale is automatic
    osc_hold_peak: f32 = 0,
    /// WHAT THE BEAM IS: resolved every frame from the page, the
    /// cursor and the rack — the same answer the piano gets.
    osc: OscSrc = .{},
    /// the last note the keyboard played, IT numbering (0 = none). The
    /// TIMEBASE is locked to its period, which is the whole reason an
    /// instrument scope can stand still where the mix scope cannot.
    osc_note: u8 = 0,
    /// whole cycles across the beam, for the readout (0 = free-running)
    osc_cycles: u16 = 0,
    /// the window's peak, 0..1 — the number the readout prints in dBFS
    osc_peak: f32 = 0,
    /// XVIII.d THE MOD STRIP — the armed DUST/DUSK slot's four LFOs
    /// and its mod envelopes, packed (dust.packModStrip), plus the
    /// mask of which are shaped. `osc_mod_on` is the whole question of
    /// whether the band grows the strip at all: only the two synth
    /// families have modulation to watch.
    osc_mod: u64 = 0,
    osc_mod_live: u16 = 0,
    osc_mod_on: bool = false,

    /// the probe did not move this frame: the source is not rendering
    /// at all (a stopped transport, an unarmed slot), which reads as a
    /// flat line and never as a frozen waveform
    osc_still: bool = true,

    /// XVIII.h THE PANE SCROLL — how far the instruments page's DETAIL
    /// side has walked up under the cursor, and how far down its
    /// content reaches (both in the pane's own rows). Derived once a
    /// frame by `insview.followDetailScroll` from a measuring draw:
    /// nothing sets them by hand, and no face knows they exist.
    det_scroll: usize = 0,
    det_reach: usize = 0,

    /// M40 THE SAMPLE SURGERY: [EDIT]/'a' on a P## — the PCM ops
    /// popup. Fully modal; the working buffers live in the Session,
    /// this is the reducer state + the display mirror.
    pcm_popup: bool = false,
    pcm: pcmedit.State = .{},
    /// the popup auto-marked the cursor's side (opsOpen's rule): ESC
    /// takes the mark away again
    bounce_marked: bool = false,
    /// THE SAVE REPORT (VIII.5): m64's ruling — every save that kept
    /// content nothing plays opens this, both formats. The report is a
    /// SNAPSHOT of the file just written, so it cannot move under the
    /// reader; `save_cleared` flips the popup to its receipt face after
    /// CLEAR ALL, which is the one thing that can change it.
    /// THE FX TRANSLATE's REPORT (XII.7). A snapshot, taken at the
    /// paste and never re-derived — like the save report it explains a
    /// gesture that has already happened, so it must not move under
    /// the reader. It opens itself: a translate that dropped anything
    /// has a reason for every cell, and a reason nobody sees is a
    /// reason nobody has.
    fxr_popup: bool = false,
    fxr_report: fxacross.Report = .{},
    fxr_scroll: usize = 0,
    save_popup: bool = false,
    save_report: savereport.Report = .{},
    save_scroll: usize = 0,
    save_cleared: usize = 0,
    save_bytes: usize = 0, // what CLEAR ALL took out of the next save
    /// The two-press arm for CLEAR ALL, on `frame_no` (CONFIRM_FRAMES),
    /// because one DEL is quickly pressed.
    save_confirm_until: u64 = 0,
    save_name_buf: [40]u8 = @splat(' '),
    save_name_len: usize = 0,
    undo_scroll: usize = 0, // rows scrolled from the NEWEST entry
    /// The popup's SELECTED entry (list order, 0 = newest) — ENTER
    /// travels the HEAD to it (II.1). Drawn as a text '>' so the
    /// dumps can see it (the cursor is a COLOUR, GOTCHAS).
    undo_sel: usize = 0,
    undo_view: undo.View = .{},
    undo_name_buf: [24]u8 = @splat(' '),
    undo_name_len: usize = 0,
    /// The gesture ^Z takes here when this thing has no steps: its list's last.
    undo_list_buf: [48]u8 = @splat(' '),
    undo_list_len: usize = 0,
    // (VII.2 retired `undo_sd`: it existed only to say "this scope's ins
    // column is hex", and now every ins column is)
    /// NEW SWM… (s59, X.7): the cockpit's SW-format picker. One button
    /// cannot carry four verbs — `.swm/.sws/.swt/.swq` are four
    /// different tunes, not four spellings of one — so the button opens
    /// this and the ROW is the choice. `newsw_sel` is the CHIP COUNT
    /// minus one, which is also the row and the LAYOUTS index.
    newsw_popup: bool = false,
    newsw_sel: u8 = 0,
    // pattern-length popup ('l' on the pattern page): digit entry
    len_popup: bool = false,
    /// THE FX PICKER (IV.5): ENTER on an FX / SW-note field opens the
    /// all-effects list; ENTER in it enters the picked effect.
    fx_popup: bool = false,
    fxpick: fxpick.State = .{},
    /// THE IMPORT (s45): the rack's IMPORT button opens another
    /// module's parts as a list — a SW bank's instruments, or (V.3) an
    /// `.it`'s samples; the SOURCE FILE picks which. The MODULE is the
    /// session's (it owns the allocation and frees it when the popup
    /// closes); this is the borrowed view, null whenever the popup is
    /// down.
    import_popup: bool = false,
    import: insimport.Picker = .{},
    import_src: ?insimport.Src = null,
    import_name: []const u8 = "", // its basename, for the title
    /// +I## (the VIII refinements, m64): *"when the button is pressed, a
    /// picker for all loaded samples is presented. The user selects one
    /// sample from the picker, and then the new instrument is seeded
    /// with the sample the user chose."* No source module and no
    /// lifetime question — the samples are OURS — so this is the same
    /// list widget over `pcmSlots`, and the cursor is all it needs.
    seed_popup: bool = false,
    seed: insimport.Picker = .{},
    len_entry: [3]u8 = undefined,
    len_entry_n: usize = 0,
    /// II.2's SW face: non-null = the popup sizes the PHRASE shown by
    /// this SW track's column (a column IS a pattern), not the IT
    /// pattern. Set by the `l` key when the cursor stands on one.
    len_sw: ?u8 = null,
    /// THE MARKERS (XXI.d): the popup ALT+G opens on the cursor's cell —
    /// a decimal value (a QUANTITY, s48), ENTER sets, DEL clears, ESC.
    marker_popup: bool = false,
    marker_entry: [5]u8 = undefined,
    marker_entry_n: usize = 0,
    /// ... and the song's table, mirrored for the grid's overlay (a
    /// slice into the Song's own array; the session refreshes it on
    /// every edit and every load).
    markers: []const duet.events.Marker = &.{},

    /// GO TO PATTERN (^G). A hundred-pattern song cannot be navigated by
    /// a browse key, and walking to the song screen to find one position
    /// is a detour when you already know the number.
    goto_popup: bool = false,
    goto_entry: [3]u8 = undefined,
    goto_entry_n: usize = 0,
    /// Which SW track ^G targets, or null for the IT pattern. Set at
    /// open time (the popup is modal, so the cursor cannot wander).
    /// SW phrases speak 1-BASED numbers, like the captions and the
    /// SWM SONG matrix; the IT side keeps its 0-based ones.
    goto_sw: ?u8 = null,
    /// The last pattern ^G went to. The popup opens ON it, so ^G ENTER
    /// is "back to where I was working" — the gesture you make most
    /// while cutting between two sections of a long song.
    goto_last: u16 = 0,
    /// The pre-filled value has not been touched yet, so the first DIGIT
    /// replaces it instead of appending to it. Without this, opening on
    /// "12" and typing "7" would give you 127.
    goto_fresh: bool = false,
    // transient status line (keymap reloads etc.), header right side
    /// The transient receipt. It was 64 bytes for years while the bar it
    /// draws on is at least 80 columns wide, so SIX shipped messages had
    /// been silently CUT MID-WORD — "…SAVE writ", "…the cockpit m". A
    /// receipt that stops in the middle of a word teaches nothing, and
    /// nothing on screen said it had been shortened. 120 = the widest
    /// row the dumps use; the DRAW clips to whatever the terminal can
    /// actually show (see drawHeader), so growing this can never make a
    /// long message vanish at the 80-column floor instead. (VIII.6)
    status_buf: [120]u8 = undefined,
    status_len: usize = 0,
    status_until: u64 = 0, // frame_no deadline
    status_at: u64 = 0, // frame_no it was set (D4: its fade is read off this)
    /// XXVIII D3: a commit the undo counter cannot see (a kept name —
    /// its typing was recorded key by key) asks for the flash here.
    flash_req: bool = false,
    status_important: bool = false, // pink = the safety confirms (m64)
    // footer key hint, built from the LOADED keymap (main.zig) so the
    // line stays truthful when the layout changes
    key_hint_buf: [112]u8 = undefined,
    key_hint_len: usize = 0,
    // instrument mode (M6a)
    sid_pool: []const swinst.SwInstrument = &.{},
    sid_files: []const []const u8 = &.{}, // basenames, parallel to sid_pool
    ins_sel: usize = 0,
    /// THE RACK'S SCROLL, IN THE SECTION'S OWN ROWS (s53) — the list
    /// draws `rackStart() + ins_scroll + i`, so this counts from the
    /// page's first slot and NOT from the head of the concatenated
    /// rack. Before M27 the two readings were the same number (the list
    /// began at index 0); with the IT halves preallocated to `$FF` they
    /// are 255 apart. `clampRackScroll` is the only thing that should
    /// move it.
    ins_scroll: usize = 0,
    /// THE RACK'S SECTION (M27, m64's ruling): the unified list stopped
    /// being one list. Each kind is its own PAGE and TAB cycles them,
    /// list on the left and detail on the right exactly as before —
    /// because with every slot preallocated a concatenated I##+P##+S##+
    /// W## rack would be ~580 rows of mostly nothing.
    rack_sec: RackSec = .iti,
    /// Where the cursor was left in each section, so TAB comes back to
    /// where you were rather than to the top.
    sec_sel: [RACK_SECS]u16 = @splat(0),
    // THE SWI EDITOR (session 15): the rack keeps the piano, and the
    // cursor SHIFTS into the detail pane (RIGHT/ENTER) to edit the
    // selected SID instrument — ESC hands it back. No mode, no badge:
    // where the cursor is IS what the keys mean.
    ins_focus: InsFocus = .rack,
    /// THE OPEN TEXT FIELD (s166): an editor's NAME or macro LABEL
    /// takes keys only after ENTER opens it — the project page's rule,
    /// one law for every name. ENTER keeps the text, ESC takes it back.
    /// `text_stamp` is the scope's undo stamp when it opened: ESC undoes
    /// the typing only if something was pushed since, so it can never
    /// eat an older edit.
    text_edit: bool = false,
    text_stamp: u64 = 0,
    swi_ed: swiedit.Editor = .{},
    /// The chord face's cursor (IV.4): which chord the ◀ ▶ selector
    /// stands on, and which row of it.
    chord_ed: chordedit.Editor = .{},
    /// Which rack selection last SEEDED the chord selector (s39): a
    /// SID instrument whose default-chord byte names a chord shows
    /// that chord — what its arp $7F will actually run — but only
    /// when the selection MOVES, so a manual ◀ ▶ pick survives edits.
    chord_seed_sel: usize = std.math.maxInt(usize),
    /// The ACTIVE chord table's mirror (s37) — the module's or the
    /// session's, synced each frame so the face (and its dumps) draw
    /// from State alone.
    chords_view: []const u8 = &.{},
    /// Which rack SID slot (offset past sidBase) the open .swi save
    /// dialog targets: the slot SAVE was asked of, whatever the cursor
    /// does under the dialog (s37).
    swi_save_idx: ?u16 = null,
    /// THE SAMPLE EDITOR (session 16): the same focus shift over a P##
    /// entry. Which of the two reducers the keys reach is decided by
    /// what the rack cursor NAMES, never by a mode.
    smp_ed: smpedit.Editor = .{},
    /// THE I## EDITOR (I.2b): the same focus shift a third time, over
    /// an IT instrument — the sub-page strip, the GENERAL grid and the
    /// note map. Its sub-page is a GLANCE (nothing saves it).
    iti_ed: insedit.Editor = .{},
    // ---- DUST (XIII.b) ----------------------------------------------
    /// The session's patch bank, mirrored each frame (the `chords_view`
    /// rule: the faces and their dumps draw from State alone).
    dust_bank: []const dustm.Patch = &.{},
    /// THE SLOT SELECTOR (§6.1): which armed slot the editor is looking
    /// through, and therefore which instance the jam sounds. There is no
    /// jam instance anywhere in DUST — this IS the answer.
    dust_slot: u8 = 0,
    /// The D## editor's own cursor (the face strip, the VOICE grid, the
    /// four table viewports).
    dust_ed: dustedit.Editor = .{},
    /// Where each table's scan stands on the SELECTED slot right now,
    /// published from the audio thread — the four playheads, which sit
    /// at different rows because that IS the concept (§6.2).
    dust_scan: [dustm.TABLES]?u8 = @splat(null),
    /// THE BUDGET ROW, §6.2: register writes and table steps per second
    /// on the selected slot, plus the worst callback in the window.
    dust_writes: u32 = 0,
    dust_steps: u32 = 0,
    dust_peak_writes: u32 = 0,
    /// XIII.c — THE RESOLUTION PANEL's live layers for the selected
    /// slot: base | held | mod | final, per parameter AND PER VOICE,
    /// plus the step that wrote the held value. Read off the audio
    /// thread's own publication once a frame; all zero (and `live`
    /// false) when nothing is sounding, and the panel then draws the
    /// patch's bases.
    dust_res: [dustm.N_RES][3]dustm.ResView = @splat(@splat(.{})),
    dust_res_live: bool = false,
    /// XIII.e — the MACRO face's NOW column: what the COLUMN is holding
    /// on the selected slot. `null` in a macro means nothing has been
    /// sent to it, which is not the same as a zero (§5.4).
    dust_vel: u8 = dustm.VEL_MAX,
    dust_macro_sel: u8 = 0,
    dust_macro: [dustm.MACROS]?u8 = @splat(null),
    // ---- DUSK (XIV.a) -----------------------------------------------
    /// The session's K## bank, mirrored each frame (the dust_bank rule).
    dusk_bank: []const duskm.Patch = &.{},
    /// The armed DUSK columns' mask (`rig.duskMask()`, synced beside
    /// `syn_mask`) — the fourth dialect's own bit set.
    dusk_mask: u64 = 0,
    /// THE SLOT SELECTOR, DUSK's own (the §6.1 law one bank over):
    /// which armed slot the K## editor looks through and the jam sounds.
    dusk_slot: u8 = 0,
    /// THE PATCH IN HAND (XXXV.3), one for each synth: what a note typed in its
    /// columns says. `song_no` is the song it was picked in.
    picks: patchpick.Picks = .{},
    song_no: u32 = 0,
    /// AN EFFECT IN ONE GO (XXXV.3): from its number to its value and back.
    fx_trip: patedit.Trip = .{},
    /// The K## editor's cursor (the faces; VOICE + TABLES live since
    /// XIV.b).
    dusk_ed: duskedit.Editor = .{},
    /// Sounding note instances on the selected slot (the pool readout),
    /// published from the audio thread.
    dusk_live: u8 = 0,
    /// ... and its oscillator count of the 16-voice budget (XIV.e)
    dusk_voices: u8 = 0,
    /// XIV.b — where the NEWEST live note's scanners stand on the
    /// selected slot, per table (the TABLES face's playheads).
    dusk_scan: [duskm.TABLES]?u8 = @splat(null),
    /// XIV.d — THE RESOLUTION PANEL, DUSK's own: base | held | mod |
    /// final per parameter for the NEWEST instance on the selected
    /// slot, plus the table step that wrote each held value. Voice-less
    /// (one oscillator per note until XIV.e).
    dusk_res: [duskm.N_RES]duskm.ResView = @splat(.{}),
    dusk_res_live: bool = false,
    /// XIV.f — the MACRO face's NOW column, DUSK's own: what the COLUMN
    /// is holding on the selected slot (`null` = never sent, §5.4).
    dusk_vel: u8 = duskm.VEL_MAX,
    dusk_macro_sel: u8 = 0,
    dusk_macro: [duskm.MACROS]?u8 = @splat(null),
    jam_octave: u8 = 3, // keyboard base octave (0..7)
    jam_ready: bool = false,
    sid_model_name: []const u8 = "8580",
    /// X.5: did the PAIRING bring in the IT half? (Mirrors the session's
    /// `coplay_guest`.) Only the cockpit's one morphing button reads it —
    /// it decides whether the inverse verb says DROP IT or DROP SWM.
    coplay_guest_it: bool = false,
    // one slot per SW TRACK (3 per chip, up to 4 chips): a .sws draws
    // six playheads, a .swq twelve
    swm_ptns: [swmod.MAX_TRACKS]usize = @splat(0), // 0-based ptn per track
    swm_rows: [swmod.MAX_TRACKS]usize = @splat(0), // playhead row per track
    /// The TRANSPORT's pattern per track — kept apart from swm_ptns
    /// (what the columns SHOW) since s25's per-column browse: with ^F
    /// off you can browse phrases while the song plays, and a playhead
    /// may only paint a column whose shown phrase IS the playing one
    /// (the IT rule, per track).
    swm_play_ptns: [swmod.MAX_TRACKS]usize = @splat(0),
    /// Each track's live orderlist position, as a BYTE offset — which is
    /// what the player counts in, and what the SWM song screen converts
    /// to an entry index the way a jump operand is converted.
    swm_seqs: [swmod.MAX_TRACKS]usize = @splat(0),

    // ---- SWM SONG screen (editable since s25 — seqedit/applySeqEdit) --
    sub_view: usize = 0, // which subtune the matrix shows
    seq_pos: usize = 0, // cursor: entry index down the lists
    seq_track: usize = 0, // cursor: which track column
    seq_scroll: usize = 0, // first visible track column
    /// The subtune picker is a STOP on the same cursor, one UP from the
    /// matrix's top row — so it needs no key of its own, the way SPLIT
    /// needs no crossing key. LEFT/RIGHT then mean "pick" up there and
    /// "walk tracks" down here.
    seq_on_subtune: bool = false,
    /// ... and the stops FURTHER right along that line: the
    /// **[+ SUBTUNE] button** (the rack's virtual-last-slot idiom, one
    /// screen over) and, since s80, **the subtune's TEMPO field** (the
    /// funktempo pair — the tune's base tempo, per subtune). Only
    /// meaningful while `seq_on_subtune`; every road into the matrix
    /// resets it to the picker.
    seq_sub_stop: SubStop = .pick,
    /// THE TEMPO PANE (s80): the song face's second zone, beside the
    /// matrix — RIGHT off the last track walks in, LEFT/ESC walk back,
    /// ALT+arrows jump. Its cursor is `tempo_ed`.
    seq_on_tempo: bool = false,
    /// Whether the pane FITS at the current width (a 12-track .swq at
    /// 80 columns has ~13 free columns) — derived ONCE A FRAME beside
    /// the other clamps (IX.7's lesson: a handler-local fit check is
    /// correct exactly until someone writes another handler), and the
    /// entry keys refuse by it.
    tempo_pane_fits: bool = true,
    /// The tempo pane's cursor (s80): which program the ◀ ▶ selector
    /// stands on, and which row of it.
    tempo_ed: tempoedit.Editor = .{},
    /// The module's packed tempo table, mirrored each frame so the
    /// pane (and its dumps) draw from State alone.
    tempo_view: []const u8 = &.{},
    /// ... and the SHOWN subtune's funktempo pair, same reason.
    tempo_pair_view: [2]u8 = swmod.DEF_SUBTEMPO,
    // M8 co-playback: which grid the pattern page shows ('v' cycles;
    // only meaningful when both songs are loaded)
    grid: Grid = .it,
    /// SPLIT (F4): pin the SD block to the right edge and scroll the IT
    /// columns underneath it. Orthogonal to `grid` on purpose — see the
    /// layout() comment.
    /// SPLIT: the SD block pinned to the right edge while the IT columns
    /// scroll underneath (rig.zig § SPLIT). **On by default since IX.5** —
    /// with sixteen PCM columns the SID half starts off-screen otherwise,
    /// which is the exact problem the pin exists to solve. Inert without
    /// live chips, so a pure IT song draws the same either way.
    split: bool = true,
    /// ^W: how wide a channel column is. Session state like SPLIT and
    /// the pulse style — a glance, not a setting, so nothing saves it.
    col_view: ColView = .full,
    /// How far the PINNED side has scrolled inside the SD block (only
    /// meaningful when the block is wider than the pin's share).
    pin_scroll: usize = 0,
    // M7 hybrid: bit per pattern channel bound to a SID voice
    sid_mask: u64 = 0,
    /// XIII (DUST): bit per pattern channel that is an ARMED SYN slot.
    /// Zero in every session that has not armed one, which is what
    /// keeps every derivation below reading exactly as it did.
    syn_mask: u64 = 0,
    /// THE CANVAS HEIGHT, mirrored once a frame — the cockpit's
    /// degradation ladder is a function of it, and the KEY path
    /// (`hiddenMask`) has to resolve the same rung the DRAW path did or
    /// the cursor can stand on a row that was not painted.
    proj_h: usize = 40,
    /// ... and the width, for a message that says more where it has room.
    win_w: usize = 80,
    /// XXXIII THE PAGE SCROLLS (s177, m64's ruling): how many content
    /// rows of the PROJECT page are scrolled off the top. The page is
    /// always laid out whole (the s60 ladder retired) and a window too
    /// short for it scrolls, the cursor's row kept in view
    /// (`projview.followScroll`).
    proj_scroll: usize = 0,
    /// XXXIII THE RECENT LIST, newest first: absolute paths BORROWED
    /// from the config (main re-takes the slice after every change).
    recent: []const []const u8 = &.{},
    /// ... and which entry IS this session's own file, so the row can
    /// say "open now". Null when the session has no file, or one the
    /// list does not hold.
    recent_cur: ?usize = null,
    // visualizer screen: active mode + bar style + SID voice -> pattern
    // channel map (hybrid; 255 = unbound) for the envelope bars
    viz: Viz = .vu,
    bar_style: BarStyle = .clean,
    /// [chip][voice] -> pattern channel (255 = unbound), mirroring the
    /// player's own map. Session 17: one entry per chip in the rig.
    sid_voice_chan: [sidrig.MAX_SIDS][3]u8 = @splat(@splat(255)),
    /// The project's chip inventory + channel map, mirrored for drawing.
    rig: sidrig.Rig = sidrig.Rig.init(),
    // pattern-grid glow pulses (main.zig feeds the envelopes each frame,
    // every one decays — nothing accumulates). A quiet grid is the start;
    // PULSE on the PROJECT page turns them on, and config.zon keeps it.
    pulse: Pulse = .off,
    pulse_beat: f32 = 0, // beat-row thump envelope
    pulse_rms: f32 = 0, // master-mix RMS (scales the thump)
    chan_flash: [67]f32 = @splat(0), // per-column note flashes (64 IT + 3 SW)
    /// The grid row each flash fired on — it fades there instead of
    /// following the playhead. NO_FLASH_ROW = none lit (use the live row).
    chan_flash_row: [67]u16 = @splat(NO_FLASH_ROW),
    /// Frames left at full brightness before the decay starts.
    chan_flash_hold: [67]u8 = @splat(0),

    pub fn page(self: *const State) Page {
        return self.nav.page();
    }
    /// WHICH FACES THE ARRANGE RUNG HAS, derived from what is loaded —
    /// the IT order list while there is an IT song, the SWM matrix while
    /// there is a `.swm`. Called before any setPage and once a frame, so
    /// TAB only ever flips between two screens that both have something
    /// behind them (screens.zig, rule 3's caveat).
    pub fn syncFaces(self: *State) void {
        self.nav.setFaces(SONG_ROW, self.module != null, self.swm != null);
    }

    pub fn setPage(self: *State, p: Page) void {
        self.nav.setPage(p);
    }
    /// Ctrl+Up/Down: walk the rungs (no wrap, sticky half untouched).
    pub fn moveScreen(self: *State, dy: i8) Page {
        return self.nav.move(dy);
    }
    /// TAB (.pattern) / SHIFT+TAB (.instruments): go there, or flip.
    pub fn toggleWork(self: *State, want: Page) void {
        self.nav.toggleWork(want);
    }
    pub fn setKeyHint(self: *State, hint: []const u8) void {
        const n = @min(hint.len, self.key_hint_buf.len);
        @memcpy(self.key_hint_buf[0..n], hint[0..n]);
        self.key_hint_len = n;
    }
    pub fn keyHint(self: *const State) []const u8 {
        if (self.key_hint_len == 0)
            return "F5 play  F7 cont  F6 pattern  F8 stop  ? help  TAB pat/ins  ^UP/DN";
        return self.key_hint_buf[0..self.key_hint_len];
    }

    /// XXI.d THE MARKERS: the marker standing on (this pattern, row,
    /// channel), if any — the grid's overlay and the popup ask.
    pub fn markerAt(self: *const State, row: usize, chan: usize) ?u16 {
        for (self.markers) |m| {
            if (m.pattern == self.pattern_idx and m.row == row and m.chan == chan) return m.value;
        }
        return null;
    }

    /// Does the offer stand in front? It waits behind the save it asked for
    /// itself, and behind that save's note.
    pub fn offerUp(self: *State) ?*rescueask.Offer {
        if (self.then != null or self.note != null) return null;
        return if (self.offer) |*o| o else null;
    }

    pub fn setStatus(self: *State, msg: []const u8) void {
        self.status_important = false;
        const n = @min(msg.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], msg[0..n]);
        self.status_len = n;
        self.status_at = self.frame_no;
        self.status_until = self.frame_no + 240; // ~4 s at 60 fps
    }

    /// XXVIII D4: the message's colour at this frame — in from the
    /// header's ground, held at white, dimmed to the furniture colour,
    /// and (the last `status_out_ms`) out to the ground before it goes.
    /// The pink confirm only fades in: its window is armed to the end.
    /// SETTLED (every headless picture) is the white it always was.
    pub fn statusColour(self: *const State) Rgb {
        const full = if (self.status_important) theme.accent_pink else theme.text_bright;
        if (motion.settled) return full;
        const now = self.frame_no;
        const T = struct {
            fn at(start: u64, ms: u32, now_: u64) f32 {
                return motion.ease(theme.status_curve, motion.Anim.begin(start, motion.frames(ms)).t(now_));
            }
        };
        const fin = T.at(self.status_at, theme.status_in_ms, now);
        var col = theme.mix(theme.header_bg, full, fin);
        if (self.status_important) return col;
        const dim_at = self.status_at + motion.frames(theme.status_in_ms + theme.status_hold_ms);
        if (now > dim_at) col = theme.mix(full, theme.text_dim, T.at(dim_at, theme.status_dim_ms, now));
        if (theme.status_out_ms > 0) {
            const out_at = self.status_until -| motion.frames(theme.status_out_ms);
            if (now > out_at) col = theme.mix(col, theme.header_bg, T.at(out_at, theme.status_out_ms, now));
        }
        return col;
    }

    /// The key an action has in the live layout; "" = none.
    pub fn key(self: *const State, a: kb_mod.Action) []const u8 {
        return if (self.km) |km| km.label(a) else "";
    }

    /// ... and its second one, for a sentence that names both; "" = it has one.
    pub fn key2(self: *const State, a: kb_mod.Action) []const u8 {
        const km = self.km orelse return "";
        var it = std.mem.tokenizeScalar(u8, km.labelAll(a), ' ');
        _ = it.next();
        return it.next() orelse "";
    }

    /// The pink class: a second press is armed, or a save went wrong.
    /// Displays for exactly CONFIRM_FRAMES — arm deadlines must use the
    /// same constant so message and window die together.
    pub fn setStatusImportant(self: *State, msg: []const u8) void {
        self.setStatus(msg);
        self.status_important = true;
        self.status_until = self.frame_no + CONFIRM_FRAMES;
    }
    pub fn status(self: *const State) ?[]const u8 {
        if (self.status_len == 0 or self.frame_no >= self.status_until) return null;
        return self.status_buf[0..self.status_len];
    }

    pub fn isSidChan(self: *const State, chan: usize) bool {
        return (self.sid_mask >> @intCast(chan)) & 1 != 0;
    }

    /// Is this pattern channel an armed DUST slot (XIII)?
    pub fn isDustChan(self: *const State, chan: usize) bool {
        return chan < 64 and (self.syn_mask >> @intCast(chan)) & 1 != 0;
    }

    pub fn isDuskChan(self: *const State, chan: usize) bool {
        return chan < 64 and (self.dusk_mask >> @intCast(chan)) & 1 != 0;
    }

    /// WHICH DIALECT A CHANNEL SPEAKS — the one place the question is
    /// asked, so the grid, the editor and the preview can never
    /// disagree about a column.
    pub fn colKindOf(self: *const State, chan: usize) patedit.ColKind {
        return patedit.kindOf(chan, self.sid_mask, self.syn_mask, self.dusk_mask);
    }

    /// The DUST slot a channel drives, or null. Armed slots only.
    pub fn dustSlotOf(self: *const State, chan: usize) ?usize {
        if (!self.isDustChan(chan)) return null;
        return @as(usize, chan) - sidrig.DUST_BASE;
    }

    /// The DUSK slot a channel drives, or null. Armed slots only (XIV).
    pub fn duskSlotOf(self: *const State, chan: usize) ?usize {
        if (!self.isDuskChan(chan)) return null;
        return @as(usize, chan) - sidrig.DUSK_BASE;
    }

    /// Which chip and voice a pattern channel drives. Everything that
    /// used to assume "voice v of THE chip" — envelope bars, note
    /// flashes, VU labels — goes through here now.
    pub fn sidLocOf(self: *const State, chan: usize) ?struct { chip: usize, voice: usize } {
        for (self.sid_voice_chan, 0..) |chip, ci| {
            for (chip, 0..) |ch, v| {
                if (ch == chan) return .{ .chip = ci, .voice = v };
            }
        }
        return null;
    }

    /// Total live SID columns across every chip.
    pub fn sidChanCount(self: *const State) usize {
        return @popCount(self.sid_mask);
    }

    /// The instrument number note entry writes on THIS channel. Every
    /// dialect but one answers from the kind alone (`stampFor`); a DUST or
    /// DUSK column's answer is the patch PICKED for its slot (XXXV.3), else
    /// the slot's own.
    pub fn stampForChan(self: *const State, chan: usize) u8 {
        return switch (self.colKindOf(chan)) {
            .syn => self.patchFor(.dust, self.dustSlotOf(chan) orelse return 0),
            .dusk => self.patchFor(.dusk, self.duskSlotOf(chan) orelse return 0),
            else => |kind| self.stampFor(kind),
        };
    }

    /// The patch a slot's column writes, and its strip shows: D01.. / K01..,
    /// 1-based.
    pub fn patchFor(self: *const State, bank: patchpick.Bank, slot: usize) u8 {
        return self.picks.of(bank) orelse switch (bank) {
            .dust => self.rig.dust[slot].patch,
            .dusk => self.rig.dusk[slot].patch,
        } +| 1;
    }

    /// Which patch the rack's cursor is on, for which slot; null = the page or
    /// the list is another.
    fn patchHere(self: *const State) ?patchpick.Here {
        if (self.page() != .instruments) return null;
        return switch (self.rackSec()) {
            .dust => .{ .bank = .dust, .patch = @intCast((self.dustSelIdx() orelse return null) + 1) },
            .dusk => .{ .bank = .dusk, .patch = @intCast((self.duskSelIdx() orelse return null) + 1) },
            else => null,
        };
    }

    /// WHAT THE KEYS DID, looked at before the next one and once a frame: the
    /// patch under the cursor of its list is in hand, and a step away from an
    /// effect ends its trip.
    pub fn look(self: *State) void {
        self.picks.look(self.patchHere());
        self.fx_trip.look(self.fxPlace());
    }

    fn fxPlace(self: *const State) patedit.Trip.Place {
        const trk = if (self.swm == null) null else self.colSwTrack(self.cursor_chan);
        return .{
            .page = @intFromEnum(self.page()),
            .pat = if (trk) |x| self.swm_ptns[@min(x, swmod.MAX_TRACKS - 1)] else self.pattern_idx,
            .chan = self.cursor_chan,
            .row = self.cursor_row,
            .field = self.cursor_field,
        };
    }

    /// `ch` has been written into the field under the cursor; `valued` says
    /// whether the effect that stands there now takes a value.
    pub fn fxTyped(self: *State, kind: patedit.ColKind, ch: u8, valued: bool) void {
        self.fxGo(self.fx_trip.typed(self.fxPlace(), kind, patedit.fieldAt(kind, self.cursor_field), ch, valued));
    }

    /// ... and one picked from the effect list, with the cursor on its number.
    pub fn fxPicked(self: *State, kind: patedit.ColKind, valued: bool) void {
        if (patedit.fieldAt(kind, self.cursor_field) != .fx) return;
        self.fxGo(self.fx_trip.numberDone(self.fxPlace(), valued));
    }

    fn fxGo(self: *State, step: patedit.Trip.Step) void {
        switch (step) {
            .stay => {},
            .to_value => self.cursor_field += 1,
            .home => self.cursor_field -= 1,
        }
    }

    /// WHY A TYPED NOTE CANNOT SOUND (XXXV.3), null when it can: its P## or I##
    /// is empty, or the I## has no sample on that key. It looks right on the
    /// grid, and that is where a first evening ends. (A SID column without a
    /// sound says so itself, `previewEntry`.)
    pub fn silentWhy(self: *const State, chan: usize, cell: itf.Cell, buf: []u8) ?[]const u8 {
        const m = self.module orelse return null;
        if (cell.ins == 0 or cell.note == 0 or cell.note > 120) return null;
        const by_ins = m.flags.instruments;
        const tag: u8 = if (by_ins) 'I' else 'P';
        const list: RackSec = if (by_ins) .iti else .smp;
        const i: usize = cell.ins - 1;
        const blank = if (by_ins) i >= m.instruments.len or m.instruments[i].isBlank() else self.smpSilent(cell.ins);
        // F4 goes to the list one was on, and that can be another one
        const f4 = self.key(.page_rack);
        const there = f4.len > 0 and self.rackSec() == list;
        const go = if (there) f4 else "ENTER on the number";
        if (!blank) {
            if (!by_ins or !self.smpSilent(m.instruments[i].note_map[cell.note - 1].sample)) return null;
            return std.fmt.bufPrint(buf, "SILENT: I{X:0>2} has no sample on this key - {s} goes to the {s}, MAP gives it one", .{
                cell.ins, go, @as([]const u8, if (there) "list" else "slot"),
            }) catch null;
        }
        if (self.sidInHand()) |at| if (self.firstSidChip()) |chip| {
            return std.fmt.bufPrint(buf, "SILENT: CH{d:0>2} plays samples, and {c}{X:0>2} is empty - your S{X:0>2} plays in {d}:1 ({s})", .{
                chan + 1, tag, cell.ins, at - self.sidBase() + 1, chip + 1, self.key(.zone_next),
            }) catch null;
        };
        const load = self.key(.open_instrument);
        return std.fmt.bufPrint(buf, "SILENT: {c}{X:0>2} is empty - {s} goes to the {s}, {s} loads a sound", .{
            tag, cell.ins, go, @as([]const u8, if (there) "list" else "slot"), if (load.len > 0) load else "LOAD",
        }) catch null;
    }

    /// The S## a note in a SID column would get, when it holds a sound, else the
    /// first that does.
    fn sidInHand(self: *const State) ?usize {
        if (self.last_sid_sel) |i| if (i -% self.sidBase() < self.sid_pool.len and !self.sid_pool[i - self.sidBase()].isBlank()) return i;
        return self.firstFilledPool();
    }

    /// No PCM behind this P## number (0 = none is named).
    fn smpSilent(self: *const State, n: u8) bool {
        const m = self.module.?;
        return n == 0 or n > m.samples.len or m.samples[n - 1].data.len == 0;
    }

    /// The first SID chip with columns in this song.
    fn firstSidChip(self: *const State) ?usize {
        for (self.sid_voice_chan, 0..) |chans, ci| {
            for (chans) |ch| if (ch < 64 and self.isSidChan(ch)) return ci;
        }
        return null;
    }

    /// Total entries in the unified instrument list: IT instruments,
    /// then PCM samples, then loose SID instruments (.swi), then the
    /// SWM's embedded instrument bank.
    pub fn insCount(self: *const State) usize {
        return self.sidBase() + self.sid_pool.len + self.swmInsCount();
    }
    pub fn swmInsCount(self: *const State) usize {
        return if (self.swm) |sm| sm.instruments.len else 0;
    }
    /// The pattern page's pure SWM track view: always when the SWM is
    /// the only song; in co-playback only on the .swm grid ('v' cycles).
    pub fn swmView(self: *const State) ?*const swmod.SwModule {
        if (self.module != null and self.grid != .swm) return null;
        return self.swm;
    }
    /// How many SW tracks the loaded module has: 3 per SID chip, so a
    /// .swm is 3 columns and a .sws 6. Zero without a SW module.
    pub fn swTracks(self: *const State) usize {
        return if (self.swm) |sm| sm.tracks() else 0;
    }

    /// The phrases the SW columns are SHOWING, one 0-based pattern index
    /// per track (M26). This is what `swmod.combinationRows` reads to
    /// size the row axis, and what the end faces measure against; it is
    /// empty without a SW module, so no caller special-cases that.
    pub fn shownPtns(self: *const State) []const usize {
        return self.swm_ptns[0..@min(self.swTracks(), swmod.MAX_TRACKS)];
    }

    /// The combined grid: IT channels + the SW tracks on one row axis
    /// (co-playback only — needs both songs). True for UNITY and POLY —
    /// they share layout, headers and flash indexing; only the row
    /// mapping differs (see polyOn).
    pub fn unityOn(self: *const State) bool {
        return (self.grid == .unity or self.grid == .poly) and
            self.module != null and self.swm != null;
    }
    /// The POLY grid: the combined grid runs to the LONGEST pattern and
    /// every block renders at row % its own length (polymeter wrap).
    pub fn polyOn(self: *const State) bool {
        return self.grid == .poly and self.module != null and self.swm != null;
    }
    /// How many of the visible columns belong to the IT module (unity
    /// grid: the SW tracks are appended after these).
    pub fn unityItChans(self: *const State) usize {
        return if (self.module != null) self.rig.colCount() else 0;
    }

    /// THE COLUMN MAP (session 17). Everything on the pattern page walks
    /// view COLUMNS; this is the one place a column becomes a pattern
    /// channel. They stopped being the same number when the SD block got
    /// its fixed home at 52..63 while still DRAWING right after the live
    /// IT columns — column 5 of a four-PCM duet is channel 53.
    ///
    /// null = the column is not an IT channel at all: an appended SW
    /// track on the unity/poly grids, or any column of the pure SWM grid.
    pub fn colChan(self: *const State, col: usize) ?usize {
        if (self.swmView() != null) return null;
        if (self.module == null) return null;
        if (self.unityOn() and col >= self.unityItChans()) return null;
        return @as(?usize, self.rig.colChan(col) orelse return null);
    }

    /// Which SW track a column is, or null when it is an IT channel.
    pub fn colSwTrack(self: *const State, col: usize) ?usize {
        if (self.swmView() != null) return col;
        if (self.unityOn() and col >= self.unityItChans())
            return col - self.unityItChans();
        return null;
    }

    /// Is this CHANNEL audibly silenced right now — saved mute, strip
    /// glance, or solo exclusion? The same composition publishMixMasks
    /// feeds the audio side; the pattern grid dims these columns, so
    /// mute is visible where you WRITE, not just on the console. (M17)
    pub fn chanSilent(self: *const State, chan: usize) bool {
        if (chan >= itf.MAX_CHANNELS) return false;
        const solo_any = self.soloAny();
        const chan_solo = self.mix_solo_chans >> @intCast(chan) & 1 == 1;
        if (self.rig.locOf(@intCast(chan))) |loc| {
            const bit = @as(u16, 1) <<
                @intCast(@as(usize, loc.chip) * 3 + loc.voice);
            if (self.mix_sid_mute & bit != 0) return true;
            if (self.mix_strip_mute[1 + loc.chip]) return true;
            // a bound voice survives a solo by its CHANNEL, its CHIP's
            // strip, or its own VOICE bit — publishMixMasks' law, the
            // same three doors (s118)
            if (solo_any and !chan_solo and
                self.mix_solo_voices & bit == 0 and
                self.mix_solo_strips >> @intCast(1 + loc.chip) & 1 == 0)
                return true;
            return false;
        }
        // XIV.b+: a DUSK column answers to its OWN strip now — the
        // DUST arm's law one bank over (never the IT-SUM's mute; the
        // slot's bus is its own).
        if (self.duskSlotOf(chan)) |sl| {
            const si: u5 = @intCast(mixedit.duskStripIndex(@intCast(sl)));
            if (self.mix_strip_mute[si]) return true;
            if (solo_any and !chan_solo and
                self.mix_solo_strips >> si & 1 == 0) return true;
            return false;
        }
        // XIII.b+: a SYN column answers to its OWN strip, not to the
        // IT-SUM's — a DUST slot never passes through the PCM bus, so
        // muting the sum must not dim its columns.
        if (self.dustSlotOf(chan)) |sl| {
            const si: u4 = @intCast(mixedit.synStripIndex(@intCast(sl)));
            if (self.mix_strip_mute[si]) return true;
            if (solo_any and !chan_solo and
                self.mix_solo_strips >> si & 1 == 0) return true;
            return false;
        }
        const m = self.module orelse return false;
        if (m.chan_pan[chan] & 128 != 0) return true;
        if (self.mix_strip_mute[0]) return true;
        if (solo_any and !chan_solo and self.mix_solo_strips & 1 == 0)
            return true;
        return false;
    }

    /// Is chip `c`'s voice `v` soloed BY ITSELF — its own bit in
    /// `mix_solo_voices` (an SW track's solo, s118), or the channel
    /// solo of the SD column bound to it? The console's SID strip
    /// draws the three answers as dots under SOLO.
    pub fn voiceSoloed(self: *const State, c: usize, v: usize) bool {
        if (c >= sidrig.MAX_SIDS or v >= sidrig.VOICES) return false;
        if (self.mix_solo_voices >> @intCast(c * 3 + v) & 1 == 1) return true;
        const ch = self.rig.chips[c].chans[v];
        return ch < itf.MAX_CHANNELS and
            self.mix_solo_chans >> @intCast(ch) & 1 == 1;
    }

    /// Is ANY solo live? The three solo words are one set — a solo in
    /// any of them silences everything the others do not name.
    pub fn soloAny(self: *const State) bool {
        return self.mix_solo_chans != 0 or self.mix_solo_strips != 0 or
            self.mix_solo_voices != 0;
    }

    /// ... and the COLUMN form: SW-track columns map trk = chip*3+voice
    /// onto the same room facts (an SWM track and an SD voice mute the
    /// same way — the gate mask covers both at the register funnel).
    /// A track solos by its VOICE bit (`mix_solo_voices`, s118) or its
    /// chip's strip; it has no pattern channel, so `mix_solo_chans`
    /// can never name it.
    pub fn colSilent(self: *const State, col: usize) bool {
        if (self.colSwTrack(col)) |trk| {
            if (trk >= 12) return false;
            const chip = trk / 3;
            if (self.mix_sid_mute >> @intCast(trk) & 1 == 1) return true;
            if (self.mix_strip_mute[1 + chip]) return true;
            if (self.soloAny() and
                self.mix_solo_voices >> @intCast(trk) & 1 == 0 and
                self.mix_solo_strips >> @intCast(1 + chip) & 1 == 0)
                return true;
            return false;
        }
        if (self.colChan(col)) |chan| return self.chanSilent(chan);
        return false;
    }

    /// XVIII THE SCOPE — the MID-SONG GRID RULE, pure and testable.
    /// On the pattern page with the song RUNNING, the cursor's COLUMN
    /// shows ITSELF on the scope: an SD voice → its chip, an SW track →
    /// its chip (`trk/VOICES`, the module's own chip, which the jam's
    /// fixed chip 0 could never show), an IT column → its channel.
    /// Returns null when the rule does not apply — off the grid,
    /// stopped, or a DUST/DUSK column, which the caller answers through
    /// the jam target (the slot selector) instead.
    ///
    /// This is the half that REGRESSED TWICE (s118b): it lived nested
    /// inside a rack-selection branch of `main.zig`'s `oscSourceOf`, so
    /// an SD column scoped only when the rack happened to hold an S##.
    /// Lifted here it is one fact `zig build test` holds, and the
    /// caller consults it FIRST — a running column's own source can
    /// never again depend on what the rack has selected. It is a simple
    /// sibling of `colSilent`: both switch on the column's KIND, and
    /// the flash driver switches on the same facts, so the three read
    /// one column-kind vocabulary and cannot drift.
    pub fn gridScopeSource(self: *const State) ?OscSrc {
        if (self.page() != .pattern or !self.playing) return null;
        var src: OscSrc = .{};
        var nb: [28]u8 = undefined;
        var wb: [12]u8 = undefined;
        if (self.sidLocOf(self.cursor_chan)) |loc| {
            src.kind = .sid_chip;
            src.idx = @intCast(loc.chip);
            src.setName(std.fmt.bufPrint(&nb, "SID {d} voice {d}", .{
                loc.chip + 1, loc.voice + 1,
            }) catch "SID");
            src.setWhere(std.fmt.bufPrint(&wb, "chip {d}", .{loc.chip + 1}) catch "chip");
            return src;
        }
        if (self.colSwTrack(self.cursorCol())) |trk| {
            if (trk < swmod.MAX_TRACKS) {
                var lb: [8]u8 = undefined;
                const chip = trk / swmod.VOICES;
                src.kind = .sid_chip;
                src.idx = @intCast(chip);
                src.setName(std.fmt.bufPrint(&nb, "SW track {s}", .{
                    swTrackLabel(self, trk, &lb),
                }) catch "SW");
                src.setWhere(std.fmt.bufPrint(&wb, "chip {d}", .{chip + 1}) catch "chip");
                return src;
            }
        }
        if (self.colKindOf(self.cursor_chan) == .it and self.module != null) {
            src.kind = .it_chan;
            src.idx = @intCast(@min(self.cursor_chan, 63));
            src.setName(std.fmt.bufPrint(&nb, "CHANNEL {d:0>2}", .{self.cursor_chan + 1}) catch "CH");
            src.setWhere(std.fmt.bufPrint(&wb, "CH {d:0>2}", .{self.cursor_chan + 1}) catch "CH");
            return src;
        }
        return null;
    }

    /// THE GRID'S ZONES (IX.4): where the KIND of column changes, as the
    /// first column of each run. What counts as a change depends on the
    /// grid — the pure IT page splits at the SD block, the co-play grids
    /// split where the IT block ends and the SW tracks begin, and the
    /// pure SWM page has one kind of column and therefore no seam at all.
    /// One entry back means ALT+LEFT/RIGHT has nothing to cross, which
    /// the caller answers with a reason rather than a dead key.
    pub fn zoneStarts(self: *const State, out: *[screens.MAX_ZONES]usize) []const usize {
        out[0] = 0;
        if (self.swmView() != null) return out[0..1];
        if (self.unityOn()) {
            const at = self.unityItChans(); // the IT block, then the SW tracks
            if (at == 0 or at >= self.used_chans) return out[0..1];
            out[1] = at;
            return out[0..2];
        }
        // the grid's own blocks IN COLUMN ORDER (s92, m64's catch; XIV
        // adds the fourth): the IT channels, then the DUSK columns,
        // then the SYN/DUST columns, then the SD block — each a zone
        // only while it holds a column, exactly like the console's walk.
        var n: usize = 1;
        const dusk_at = self.rig.rigColStart();
        if (self.rig.duskCount() > 0 and dusk_at > 0 and dusk_at < self.used_chans) {
            out[n] = dusk_at;
            n += 1;
        }
        const syn_at = self.rig.dustColStart();
        if (self.rig.dustCount() > 0 and syn_at > 0 and syn_at < self.used_chans and
            syn_at != out[n - 1])
        {
            out[n] = syn_at;
            n += 1;
        }
        const sd_at = self.rig.sdColStart();
        if (self.rig.sdChanCount() > 0 and sd_at > 0 and sd_at < self.used_chans and
            sd_at != out[n - 1])
        {
            out[n] = sd_at;
            n += 1;
        }
        return out[0..n];
    }

    /// The view column the edit cursor sits in (the cursor itself stores
    /// a CHANNEL, so cell edits never have to think about the map).
    pub fn cursorCol(self: *const State) usize {
        if (self.swmView() != null or self.module == null) return self.cursor_chan;
        return self.rig.colOf(@intCast(@min(self.cursor_chan, 63))) orelse
            self.cursor_chan;
    }
    // ------------------------------------------- THE RACK'S SECTIONS
    //
    // `ins_sel` stays what it always was — ONE index over the
    // concatenated I##/P##/S##/W## space — so every inverse
    // (`itiSelIdx`, `smpSelIdx`, `swiSel`, `insSlotOf`), every undo
    // scope and the jam pool are untouched by M27. What changed is that
    // only ONE section is on screen at a time — and it shows ALL its
    // slots (m64, XXXIV.2: *"we need no expand/shrink anymore"*). The
    // dialed length existed to keep the way down to an [IMPORT] button
    // short, and `^P` is that button now.

    /// THE SLOT LAW's derivation for the S## pool (VIII.3b): how many
    /// slots hold something. `sid_pool.len` is the ADDRESS SPACE — 36
    /// from the first frame, in every session — so every question of
    /// the form "does this session HAVE SID instruments" reads this
    /// instead. (`swi_pool.count()` on the session side; the two are
    /// the same walk over the same array.)
    pub fn poolUsed(self: *const State) usize {
        var n = self.sid_pool.len;
        while (n > 0 and self.sid_pool[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// Does this session have this section at all?
    pub fn secExists(self: *const State, sec: RackSec) bool {
        return switch (sec) {
            .iti, .smp => self.module != null,
            .pool => self.poolUsed() > 0 or (self.module != null and self.swm == null and self.sid_mask != 0),
            .bank => self.swm != null,
            // wherever the DUST editor exists, an INSTANCE exists (m64's
            // ruling): no armed slot, no section
            .dust => self.rig.dustCount() > 0,
            .dusk => self.rig.duskCount() > 0,
        };
    }

    /// The global `ins_sel` index this section's slot 0 sits at.
    pub fn secBase(self: *const State, sec: RackSec) usize {
        return switch (sec) {
            .iti => 0,
            .smp => self.itInsCount(),
            .pool => self.sidBase(),
            .bank => self.sidBase() + self.sid_pool.len,
            .dust => self.insCount(),
            .dusk => self.insCount() + self.secSlots(.dust),
        };
    }

    /// Its ADDRESS SPACE — every one of these slots exists (M27).
    pub fn secSlots(self: *const State, sec: RackSec) usize {
        return switch (sec) {
            .iti => self.itInsCount(),
            .smp => self.itSmpCount(),
            .pool => self.sid_pool.len,
            .bank => self.swmInsCount(),
            .dust => if (self.rig.dustCount() > 0) dustm.PATCHES else 0,
            .dusk => if (self.rig.duskCount() > 0) duskm.PATCHES else 0,
        };
    }

    /// ... and how many of them hold something.
    pub fn secUsed(self: *const State, sec: RackSec) usize {
        return switch (sec) {
            .iti => if (self.module) |m| m.instrumentCount() else 0,
            .smp => if (self.module) |m| m.sampleCount() else 0,
            .pool => self.poolUsed(),
            .bank => if (self.swm) |sm| sm.instrumentCount() else 0,
            .dust => self.dustUsed(),
            .dusk => self.duskUsed(),
        };
    }

    /// The last slot of a section that holds something, as an offset in
    /// it — where `END` goes, so the first free one is a DOWN away. An
    /// empty list answers its first slot. (`secUsed` cannot say it: the
    /// patch banks COUNT their shaped slots, which is a lower number the
    /// moment there is a default one between two of them.)
    pub fn secLastUsed(self: *const State, sec: RackSec) usize {
        const past = switch (sec) {
            .dust => pastLast(self.dust_bank),
            .dusk => pastLast(self.dusk_bank),
            else => self.secUsed(sec),
        };
        return past -| 1;
    }

    fn pastLast(bank: anytype) usize {
        var n = bank.len;
        while (n > 0 and bank[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// CAN THE RACK TURN TO THIS SECTION? (s53) `secExists` says the
    /// session HAS it; this adds the SOUNDS SWITCH's veto, so the TAB
    /// cycle and the drawn page agree on which sections are stops. They
    /// have to: a sample-mode song's I## are parked, `rackSec` corrects
    /// any attempt to show them, and a cycle that stopped there anyway
    /// spent a keypress printing `I## IT INSTRUMENTS` over a page still
    /// titled `P## SAMPLES` — a dead key with a receipt (m64, s53).
    pub fn secShowable(self: *const State, sec: RackSec) bool {
        if (!self.secExists(sec)) return false;
        if (sec == .iti and self.module != null and !self.module.?.flags.instruments)
            return false; // parked: THE SOUNDS SWITCH would send us to .smp
        return true;
    }

    /// The section the rack is showing, corrected when the one it
    /// remembers has nothing behind it (a session that lost its .swm).
    pub fn rackSec(self: *const State) RackSec {
        // THE SOUNDS SWITCH picks the opening page (M27): a sample-mode
        // song's I## are PARKED, so landing on 64 empty ones would be a
        // rack that opens on the half the song does not play. The same
        // bit playback reads decides it, so the two can never disagree.
        if (self.rack_sec == .iti and self.module != null and !self.module.?.flags.instruments)
            return .smp;
        if (self.secExists(self.rack_sec)) return self.rack_sec;
        for (RACK_SEC_ORDER) |s| {
            if (self.secExists(s)) return s;
        }
        return .iti;
    }

    /// THE PART of a SID instrument the cursor is in (XXXIV.3c): one of its
    /// three tables, or a chord. null = the slot as a whole: the list, the
    /// fields on top, the buttons under the tables, and every other family.
    /// ALT+C, ALT+P, ALT+SHIFT+P and ^P all ask here.
    pub fn part(self: *const State) ?tabclip.Part {
        if (self.page() != .instruments or self.ins_sel >= self.rackEnd()) return null;
        switch (self.rackSec()) {
            .pool, .bank => {},
            else => return null,
        }
        return switch (self.ins_focus) {
            .rack => null,
            .chords => .chord,
            .editor => if (self.swi_ed.on_rare) null else tabclip.Part.of(self.swi_ed.cur.pane),
        };
    }

    /// One past the last slot of the section on screen.
    pub fn rackEnd(self: *const State) usize {
        const sec = self.rackSec();
        return self.secBase(sec) + self.secSlots(sec);
    }

    /// The last slot of the section on screen, where DOWN stops (its
    /// first index when the section has none).
    pub fn rackLast(self: *const State) usize {
        return @max(self.rackEnd() -| 1, self.rackStart());
    }

    /// Where the section on screen starts.
    pub fn rackStart(self: *const State) usize {
        return self.secBase(self.rackSec());
    }

    /// TAB ENTERS THE RACK AT THE END OF THE CYCLE (s53). `rackSectionStep`
    /// walks off the last section back to the pattern grid, so the way
    /// back in has to re-enter at the FIRST section (forward) or the
    /// LAST (backward) for the key to be the LOOP M27 promised. Handing
    /// back the remembered section instead made every section before it
    /// unreachable: on a bare boot TAB went pattern -> P## -> S## ->
    /// pattern -> S## -> pattern, and the sample list could not be
    /// reached again at all (m64's bug 3). Every OTHER road into the
    /// rack — the screen list, `selectSlot`'s ENTER-jump — still lands
    /// where it was left; only the cycle's own key restarts the cycle.
    pub fn enterRack(self: *State, forward: bool) void {
        for (0..RACK_SECS) |i| {
            const want = RACK_SEC_ORDER[if (forward) i else RACK_SECS - 1 - i];
            if (!self.secShowable(want)) continue;
            self.rack_sec = want;
            // the cycle's stops are rack PAGES, so arriving hands the
            // keys to the list — exactly as `rackSectionStep` does. A
            // cursor left in an editor would otherwise reappear inside
            // a detail pane for a slot on a different page.
            self.ins_focus = .rack;
            self.ins_scroll = 0;
            self.ins_sel = @min(
                self.secBase(want) + self.sec_sel[@intFromEnum(want)],
                self.rackLast(),
            );
            return;
        }
    }

    /// F3: THE P## LIST ITSELF, on the slot it was left on, out of whatever
    /// list or editor one was in. False = this session has no samples.
    pub fn toSamples(self: *State) bool {
        if (!self.secShowable(.smp)) return false;
        const cur = self.rackSec();
        if (cur != .smp) {
            self.sec_sel[@intFromEnum(cur)] = @intCast(@min(self.ins_sel -| self.rackStart(), 0xFFFF));
            self.rack_sec = .smp;
            self.ins_scroll = 0;
            self.ins_sel = @min(self.secBase(.smp) + self.sec_sel[@intFromEnum(RackSec.smp)], self.rackLast());
        }
        self.ins_focus = .rack;
        self.syncRackSel();
        return true;
    }

    /// ... AND F4 COMES BACK WHERE ONE WAS (XXXV.3): it wraps, so no list is
    /// out of its reach from there.
    pub fn backToRack(self: *State) void {
        if (self.secShowable(self.rackSec())) self.ins_focus = .rack else self.enterRack(true);
        self.syncRackSel();
    }

    /// KEEP THE CURSOR IN THE SCROLLED WINDOW — in the SECTION'S rows.
    /// `vis` is the list's height, which only the view knows. The whole
    /// bug this replaces was the space this arithmetic runs in: it used
    /// to follow the GLOBAL `ins_sel` and hand the result to a list that
    /// adds it to `rackStart()`, so opening P## (which starts at slot
    /// 255) scrolled the page 255 rows past its own end and drew NOTHING
    /// — no numbers, no names, no cursor, and a scrollbar pinned to the
    /// bottom of a list that was never on screen (m64's bugs 1 and 2).
    pub fn clampRackScroll(self: *State, vis: usize) void {
        const start = self.rackStart();
        const shown = self.rackEnd() -| start; // rows this page draws
        if (shown == 0 or vis == 0) {
            self.ins_scroll = 0;
            return;
        }
        const follow = @min(self.ins_sel -| start, shown - 1);
        if (follow < self.ins_scroll) self.ins_scroll = follow;
        if (follow >= self.ins_scroll + vis) self.ins_scroll = follow + 1 - vis;
        // ... and no page is ever scrolled past its own end — TAB out of
        // a long section into a short one would otherwise arrive with
        // the long one's offset still on the dial
        if (self.ins_scroll + vis > shown) self.ins_scroll = shown -| vis;
    }

    /// How many D## hold something other than the default patch. A blank
    /// D## IS the default patch (the slot law), so this is what the rack
    /// draws bright and what the `.zon` writes.
    pub fn dustUsed(self: *const State) usize {
        var n: usize = 0;
        for (self.dust_bank) |*p| {
            if (!p.isBlank()) n += 1;
        }
        return n;
    }

    /// The patch a D## row names, or null off the section.
    pub fn dustSelIdx(self: *const State) ?usize {
        if (!self.secExists(.dust)) return null;
        const base = self.secBase(.dust);
        if (self.ins_sel < base or self.ins_sel >= base + dustm.PATCHES) return null;
        return self.ins_sel - base;
    }

    /// XIV — how many K## hold something other than the default patch.
    pub fn duskUsed(self: *const State) usize {
        var n: usize = 0;
        for (self.dusk_bank) |*p| {
            if (!p.isBlank()) n += 1;
        }
        return n;
    }

    /// The patch a K## row names, or null off the section.
    pub fn duskSelIdx(self: *const State) ?usize {
        if (!self.secExists(.dusk)) return null;
        const base = self.secBase(.dusk);
        if (self.ins_sel < base or self.ins_sel >= base + duskm.PATCHES) return null;
        return self.ins_sel - base;
    }

    /// Does the rack selection name something the piano can PLAY — an
    /// I##/P##/S##/W## entry, a D## or a K##? The jam gates' playability
    /// half, said ONCE. The raw `< insCount()` guard went stale the day
    /// the synth sections landed above that number: XIII.b patched the
    /// D## case at one call site, and the K## twin stayed dead until
    /// s102 — the same fixed-on-one-road disease the slot law's `>= cap`
    /// guards had. An index past every list (an empty rack) stays
    /// unplayable on purpose, so 'i'/'o' keep reaching the keymap there.
    pub fn jamSelPlayable(self: *const State) bool {
        return self.ins_sel < self.insCount() or
            self.dustSelIdx() != null or self.duskSelIdx() != null;
    }

    /// Which section a global rack index belongs to (M27).
    pub fn secOf(self: *const State, idx: usize) RackSec {
        if (self.secExists(.dusk) and idx >= self.secBase(.dusk)) return .dusk;
        if (self.secExists(.dust) and idx >= self.secBase(.dust)) return .dust;
        if (idx >= self.secBase(.bank)) return .bank;
        if (idx >= self.secBase(.pool)) return .pool;
        if (idx >= self.secBase(.smp)) return .smp;
        return .iti;
    }

    /// SELECT A SLOT BY ITS GLOBAL INDEX (M27) — and turn the rack to
    /// the page it lives on. Every road that lands on a particular
    /// instrument (the boot, a load, an import, VII.3's ENTER-jump from
    /// the grid) goes through here, because setting `ins_sel` alone
    /// would point the cursor at a row the list is not drawing.
    pub fn selectSlot(self: *State, idx: usize) void {
        self.ins_sel = idx;
        const sec = self.secOf(idx);
        self.rack_sec = sec;
        self.sec_sel[@intFromEnum(sec)] = @intCast(@min(idx -| self.secBase(sec), 0xFFFF));
    }

    /// ... and for a NEWCOMER (an import, a copy) the list goes back to
    /// its top first, so the first slot is on screen whenever it fits
    /// with the one that landed (m64, XXXIV.2). `clampRackScroll` then
    /// scrolls exactly as far as the newcomer needs.
    pub fn landOnSlot(self: *State, idx: usize) void {
        self.selectSlot(idx);
        self.ins_scroll = 0;
    }

    /// (Pinned by `rack: selectSlot turns the page` in the test block
    /// below — the s82 bug was a road that set `ins_sel` by hand and
    /// let this function drag it back.)
    /// KEEP THE CURSOR IN THE SECTION ON SCREEN (M27), once a frame.
    /// The rack's index is global, so anything that changes which
    /// section is showing — THE SOUNDS SWITCH flipping a sample-mode
    /// song to instruments, an `.swm` arriving, a load — can leave
    /// `ins_sel` pointing at a slot the list is not drawing. It walks
    /// back to where that section was left.
    pub fn syncRackSel(self: *State) void {
        const sec = self.rackSec();
        self.rack_sec = sec;
        if (self.ins_sel >= self.rackStart() and self.ins_sel <= self.rackLast()) return;
        self.ins_sel = @min(self.rackStart() + self.sec_sel[@intFromEnum(sec)], self.rackLast());
    }

    pub fn itInsCount(self: *const State) usize {
        return if (self.module) |m| m.instruments.len else 0;
    }
    pub fn itSmpCount(self: *const State) usize {
        return if (self.module) |m| m.samples.len else 0;
    }
    /// The first S## slot that actually holds an instrument, as a
    /// GLOBAL rack index — the stamp's fallback before the pool has
    /// ever been selected in. Null when the pool is empty, which is
    /// the case the receipt explains out loud.
    pub fn firstFilledPool(self: *const State) ?usize {
        for (self.sid_pool, 0..) |*ins, i| {
            if (!ins.isBlank()) return self.sidBase() + i;
        }
        return null;
    }

    /// Index of the first SID entry (= count of all IT entries).
    pub fn sidBase(self: *const State) usize {
        return self.itInsCount() + self.itSmpCount();
    }

    /// The SID-Wizard instrument the rack cursor names — a pool entry
    /// (S##) or one from the SWM's own bank (W##) — or null when the
    /// selection is an IT entry or the LOAD button.
    pub fn swiSel(self: *const State) ?*const swinst.SwInstrument {
        const base = self.sidBase();
        if (self.ins_sel < base or self.ins_sel >= self.insCount()) return null;
        const i = self.ins_sel - base;
        if (i < self.sid_pool.len) return &self.sid_pool[i];
        const sm = self.swm orelse return null;
        return &sm.instruments[i - self.sid_pool.len];
    }

    /// Is the FILE named on this pane's title row out of date with the
    /// slot? Only a W## can be: it lives in the `.swm`, which a save
    /// writes. An S## shows an ORIGIN LABEL (XVII) — the `.swi` it was
    /// read out of once — and that file is a snapshot nothing writes
    /// back to, so marking it stale would say something untrue about a
    /// file this session no longer has any relationship with.
    pub fn swiSelDirty(self: *const State) bool {
        const base = self.sidBase();
        if (self.ins_sel < base or self.ins_sel >= self.insCount()) return false;
        if (self.ins_sel - base < self.sid_pool.len) return false;
        return self.dirty;
    }

    /// The 0-based sample slot the rack cursor names (P##), or null when
    /// it names anything else. The instruments page has TWO editors
    /// behind one cursor, and this is the question that picks between
    /// them — no mode, no toggle: what the cursor NAMES decides.
    pub fn smpSelIdx(self: *const State) ?usize {
        const it_ins = self.itInsCount();
        if (self.ins_sel < it_ins or self.ins_sel >= it_ins + self.itSmpCount())
            return null;
        return self.ins_sel - it_ins;
    }

    pub fn smpSel(self: *const State) ?*const itf.Sample {
        const i = self.smpSelIdx() orelse return null;
        return &self.module.?.samples[i];
    }

    /// The 0-based IT instrument the rack cursor names (I##), or null.
    pub fn itiSelIdx(self: *const State) ?usize {
        if (self.ins_sel >= self.itInsCount()) return null;
        return self.ins_sel;
    }

    pub fn itiSel(self: *const State) ?*const itf.Instrument {
        const i = self.itiSelIdx() orelse return null;
        return &self.module.?.instruments[i];
    }

    /// Which ADDRESS SPACE a pattern column's instrument byte lives in.
    /// Three, not two: the IT columns' 1-99, the SD columns' SW window
    /// over the S## POOL, and an SWM cell's identical-looking window
    /// over the module's own BANK. The byte `02` means a different
    /// instrument in each.
    pub const InsSpace = enum { it, sd, sw };

    /// What an instrument byte NAMES, resolved for the reader.
    pub const InsAt = union(enum) {
        /// byte 0: the column is empty here (m64's VII.3 ruling — ENTER
        /// on this does nothing at all and the key falls through)
        empty,
        /// the rack index to stand on
        slot: usize,
        /// a byte in the ins column that is not an instrument: SW's
        /// `$3F` tie and the `$40+` ins-column small-FX family. Carries
        /// its own reason, the way the FX picker refuses SD note-FX.
        not_an_instrument: []const u8,
        /// PAST THE ADDRESS SPACE (VIII.3b, and the SW dialect's alone).
        ///
        /// VII.3's `.missing` is gone with the block that made it
        /// impossible: every I## and P## exists now (`$FF` slots for an
        /// `$FF` byte), so a byte can no longer name a slot the session
        /// merely has not got round to. What is left is a HARDER fact
        /// and a different sentence — an SW ins byte runs to `$3E`
        /// while SID-Wizard's instrument memory stops at 36/29/26/22 by
        /// chip count, so `$25` in a 1SID tune names an address no C64
        /// could hold. Loading more instruments will never resolve it.
        over_cap: struct { label: u8, num: u8, cap: usize },
    };

    /// THE FORWARD MAP (VII.3): a cell's instrument byte, read in the
    /// space its column speaks, resolved to the rack's unified
    /// `ins_sel`. It is the exact INVERSE of `itiSelIdx` / `smpSelIdx` /
    /// `swiSel` above, which is why it lives beside them — a mapping
    /// derived in two places drifts (GOTCHAS, s24), and the inverse is
    /// what the whole instruments page is built on.
    ///
    /// THE IT HALF ASKS THE SOUNDS SWITCH (m64's own sentence): flags
    /// bit 2 already decides whether an ins byte names an `I##` or a
    /// `P##`, and it is the same bit playback reads — so the jump and
    /// the sound can never disagree about where a number points.
    pub fn insSlotOf(self: *const State, space: InsSpace, byte: u8) InsAt {
        if (byte == 0) return .empty;
        switch (space) {
            // EVERY I## and P## EXISTS (VIII.3b): the rack's address
            // space is `$FF` slots and the ins byte is one byte, so
            // there is no such thing as an IT number with no slot —
            // the `.missing` branch that used to live here died with
            // the sentence it spoke.
            .it => {
                const m = self.module orelse return .empty;
                const n = byte - 1;
                if (m.flags.instruments)
                    return .{ .slot = @min(n, self.itInsCount() -| 1) };
                return .{ .slot = self.itInsCount() + @min(n, self.itSmpCount() -| 1) };
            },
            // both SW-dialect spaces share the byte's own split (IV.1):
            // $01-$3E an instrument, $3F a tie, $40+ a small-FX
            .sd, .sw => {
                if (byte == 0x3F)
                    return .{ .not_an_instrument = "L= is LEGATO ($3F) - a tie, not an instrument" };
                if (byte >= 0x40)
                    return .{ .not_an_instrument = "an ins-column small-FX ($40+), not an instrument" };
                const n = byte - 1;
                // ... and here the byte OUTRUNS the address space: the
                // dialect types up to $3E, the C64's instrument memory
                // stops sooner (see InsAt.over_cap)
                if (space == .sd) {
                    if (n < self.sid_pool.len)
                        return .{ .slot = self.sidBase() + n };
                    return .{ .over_cap = .{
                        .label = 'S',
                        .num = byte,
                        .cap = self.sid_pool.len,
                    } };
                }
                if (n < self.swmInsCount())
                    return .{ .slot = self.sidBase() + self.sid_pool.len + n };
                return .{ .over_cap = .{
                    .label = 'W',
                    .num = byte,
                    .cap = self.swmInsCount(),
                } };
            },
        }
    }

    /// True when the rack cursor names something the cursor can step
    /// INTO (RIGHT/ENTER) — a SID instrument, a PCM sample, or an IT
    /// instrument (I.2b).
    pub fn insEditable(self: *const State) bool {
        return self.swiSel() != null or self.smpSel() != null or self.itiSel() != null;
    }

    /// The session's file mode, derived from the mirrors (they are
    /// exactly the session facts the formula needs, so no new field
    /// has to ride the three state builders).
    pub fn fileMode(self: *const State) FileMode {
        return deriveFileMode(
            self.module != null,
            self.swm != null,
            self.project != null,
            self.rig.activeCount() > 0,
            self.poolUsed(),
            // XIII/XIV: an armed synth slot IS a duet, either engine
            self.rig.dustCount() > 0 or self.rig.duskCount() > 0,
        );
    }

    /// ... and the same question per FAMILY (s107): which synth racks
    /// this session actually has. The formula IS `secExists`'s, asked
    /// off the same mirror, so the import gate and the rack section
    /// can never disagree about whether there is somewhere to land.
    pub fn synthArms(self: *const State) Arms {
        return .{
            .dust = self.rig.dustCount() > 0,
            .dusk = self.rig.duskCount() > 0,
        };
    }

    /// THE SAMPLES A SEED CAN PICK — m64's *"all loaded samples"*, which
    /// is the ones that hold PCM and not merely the ones that are not
    /// blank: `amber.it` carries seventeen named-but-empty slots (LINER
    /// NOTES, VIII.1), and seeding an instrument with one would map 120
    /// keys onto silence.
    ///
    /// The rows carry their own `P##`, so dropping the empties renumbers
    /// nothing — which is the s46 picker's rule read the other way round
    /// (that list SHOWS its empties because its rows are the file's
    /// order and hiding them WOULD have renumbered it).
    pub fn pcmSlots(self: *const State, out: []u16) []const u16 {
        const m = self.module orelse return out[0..0];
        var n: usize = 0;
        for (m.samples, 0..) |*s, i| {
            if (n >= out.len) break;
            if (s.data.len == 0) continue;
            out[n] = @intCast(i);
            n += 1;
        }
        return out[0..n];
    }

    /// How many rows that picker has (the count alone, for the geometry
    /// and the movement clamp).
    pub fn pcmSlotCount(self: *const State) usize {
        var buf: [itf.SAMPLES_MAX]u16 = undefined;
        return self.pcmSlots(&buf).len;
    }

    /// WHICH P## the seed picker's cursor names (0-based), or null when
    /// there is nothing to pick. The row index and the sample number are
    /// two different spaces — the list skips the slots with no PCM — so
    /// one accessor owns the translation and neither the draw, the
    /// audition nor the commit does it a second time (s53's lesson).
    pub fn seedSel(self: *const State) ?usize {
        var buf: [itf.SAMPLES_MAX]u16 = undefined;
        const slots = self.pcmSlots(&buf);
        if (slots.len == 0) return null;
        return slots[@min(self.seed.sel, slots.len - 1)];
    }

    /// XVIII: the pages THE SCOPE lives on — the two WORK pages TAB and
    /// F4 circle. Anywhere else (the song, the console, the cockpit,
    /// the visualizer) the band has no rows, draws nothing, takes no
    /// ESC and the probe sleeps; it comes BACK with the page, because
    /// ALT+O is a fact about the work surface, not about where the
    /// cursor happens to be this second (s119b, m64: *"it is stealing
    /// screen space there"*). One predicate, so the rows, the draw,
    /// the open verb and the key all answer the same question.
    pub fn oscLivesHere(self: *const State) bool {
        return self.page() == .pattern or self.page() == .instruments;
    }

    /// XVIII: how many rows the scope's band claims at this size, 0
    /// when it is closed, off its pages, or the screen cannot spare
    /// them. Every reader of the band's height goes through here —
    /// the text pass, the grid's pixel layer, the sample editor's
    /// waveform — so a page the scope does not live on is full height
    /// for all of them at once.
    pub fn oscBandRows(self: *const State, cw: usize, ch: usize) usize {
        if (!self.osc_open or !self.oscLivesHere()) return 0;
        if (cw < 40 or ch < BODY_TOP + OSC_MIN_CONTENT + FOOT_ROWS) return 0;
        const content_h = ch - BODY_TOP - FOOT_ROWS;
        const extra: usize = if (self.osc_mod_on) OSC_MOD_ROWS else 0;
        if (self.osc_large) {
            // XVIII.i THE LARGE BAND: the face keeps the rows it USES
            // (insview.paneRowsUsed — the S## face's tables end; a
            // face that fills its pane answers null and keeps half),
            // never fewer than the pane's own floor, and the band
            // takes the rest. When that is no more than the tall band
            // the ladder below answers: LARGE is never smaller than
            // NORMAL, and a 24-row window has no half to give.
            const half = ch - ch / 2;
            const keep = @max(insview.paneRowsUsed(self, cw) orelse half, BODY_TOP + FOOT_ROWS + OSC_MIN_CONTENT);
            if (ch > keep + OSC_BAND_TALL + extra) return ch - keep;
        }
        if (content_h >= OSC_MIN_CONTENT + OSC_BAND_TALL + extra)
            return OSC_BAND_TALL + extra;
        if (content_h >= OSC_MIN_CONTENT + OSC_BAND_SHORT + extra)
            return OSC_BAND_SHORT + extra;
        // no room for the strip: the beam alone still fits
        if (content_h >= OSC_MIN_CONTENT + OSC_BAND_SHORT) return OSC_BAND_SHORT;
        return 0;
    }

    /// ... and the height a FACE may lay out in. A face draws its own
    /// hint at h-2 and its footer bar at h-1, so handing it the
    /// band's top row as its height puts both right above the beam —
    /// the per-field hint you dial against stays on screen, which is
    /// the whole reason the pane shrinks at all (s92: SCROLL BEFORE
    /// SACRIFICE, applied to a layer).
    pub fn oscPaneH(self: *const State, cw: usize, ch: usize) usize {
        return ch - self.oscBandRows(cw, ch);
    }

    /// The field walker's 4-field-column mask for the CURRENT grid:
    /// the SD hybrid channels, plus the SW columns on the unity/poly
    /// and SWM grids (same field shape: note/ins/fx/val).
    ///
    /// THE TRACK COUNT IS THE MODULE'S (XII.4). Both halves used to say
    /// THREE — true of a `.swm` and of nothing else — so on a `.sws`,
    /// `.swt` or `.swq` every track past the third wore the IT column's
    /// FIVE-field face: the cursor stopped on a volume field the SW
    /// dialect has no stop for, and THE MARK's seam split one grid into
    /// two "sides" at track 4.
    pub fn fieldMask(self: *const State) u64 {
        if (self.swmView() != null) return trackBits(self.swTracks(), 0);
        var m = self.sid_mask;
        if (self.unityOn()) m |= trackBits(self.swTracks(), self.unityItChans());
        return m;
    }

    /// `n` set bits starting at `base`, clamped to the 64-column word.
    fn trackBits(n: usize, base: usize) u64 {
        var m: u64 = 0;
        for (0..@min(n, swmod.MAX_TRACKS)) |t| {
            if (base + t < 64) m |= @as(u64, 1) << @intCast(base + t);
        }
        return m;
    }

    /// The same mask in COLUMN space — what the field walker needs.
    /// The walker steps a contiguous index, so it has to walk columns:
    /// with the SD block at its fixed home, walking channels would make
    /// the cursor cross forty-odd parked columns to reach the chip.
    pub fn colFieldMask(self: *const State) u64 {
        if (self.swmView() != null) return trackBits(self.swTracks(), 0);
        var m: u64 = 0;
        const n = @min(self.used_chans, @as(usize, 64));
        for (0..n) |col| {
            const sd = if (self.colChan(col)) |ch|
                self.isSidChan(ch)
            else
                true; // an appended SW track wears the same 4-field face
            if (sd) m |= @as(u64, 1) << @intCast(col);
        }
        return m;
    }

    /// THE TUNE'S ROW GRID (XII) — IT's `PHiligt`, loaded since the
    /// mark ladder needed rungs that mean something. The beat lift on
    /// the grid reads the same pair, so a waltz LOOKS like a waltz.
    pub fn beatRows(self: *const State) u8 {
        if (self.module) |m| return m.beatRows();
        // ... AND THE SW HALF HAS THE SAME NUMBER (s79): SID-Wizard's
        // header byte +5 is the *pattern highlight step*, its Shift+H/J
        // pair, and until now DUET drew every SWM grid in fours no
        // matter what the tune said. Same argument XII made for IT — a
        // waltz should LOOK like a waltz — and it is why the cockpit
        // can offer HIGHLIGHT as a knob that does something.
        if (self.swm) |sm| if (sm.header.highlight > 0) return sm.header.highlight;
        return 4;
    }

    pub fn barRows(self: *const State) u8 {
        if (self.module) |m| return m.barRows();
        // SW carries ONE highlight number, not IT's pair, so the bar is
        // four of its beats — the relation the IT default already has
        // (4 and 16) rather than a second constant that ignores it.
        if (self.swm) |sm| if (sm.header.highlight > 0)
            return @intCast(@min(@as(usize, sm.header.highlight) * 4, 255));
        return 16;
    }

    /// What THE MARK measures against. Column space (see `sel`) — the
    /// masks are re-plotted from the rig's CHANNEL homes onto the VIEW
    /// columns here (a duet's first DUSK column is channel 40 but
    /// column `it_channels`), through `colKindOf`, the one place the
    /// dialect question is answered — so the mark's walls can never
    /// disagree with what the grid draws. XII.5 closed the hole where
    /// this filled only `sd_mask`: the synth columns read as IT, and a
    /// block dragged straight across the IT↔DUST/DUSK seams. One walk
    /// builds all three masks, because `markMask` asks per drawn cell.
    pub fn selGrid(self: *const State) patsel.Grid {
        var g = patsel.Grid{
            .rows = self.n_rows,
            .chans = self.used_chans,
            .beat = self.beatRows(),
            .bar = self.barRows(),
        };
        if (self.swmView() != null) {
            g.sd_mask = trackBits(self.swTracks(), 0);
            return g;
        }
        const n = @min(self.used_chans, @as(usize, 64));
        for (0..n) |col| {
            const bit = @as(u64, 1) << @intCast(col);
            // no channel = an appended SW track: the 4-field face,
            // exactly as colFieldMask reads it
            const kind: patedit.ColKind = if (self.colChan(col)) |ch|
                self.colKindOf(ch)
            else
                .sd;
            switch (kind) {
                .it => {},
                .sd => g.sd_mask |= bit,
                .syn => g.syn_mask |= bit,
                .dusk => g.dusk_mask |= bit,
            }
        }
        return g;
    }

    /// Does the marked block stand on the IT song's columns, all of it? Only
    /// that one can be bounced: the IT song is the clock, and a SID-Wizard
    /// track has no channel in it.
    pub fn blockOnIt(self: *const State) bool {
        const r = self.sel.rect(self.selGrid()) orelse return self.module != null;
        return self.module != null and self.colChan(r.chanLo()) != null and self.colChan(r.chanHi()) != null;
    }

    /// ... and where the cursor is standing in it.
    pub fn selCursor(self: *const State) patsel.Pos {
        return .{
            .chan = self.cursorCol(),
            .field = self.cursor_field,
            .row = self.cursor_row,
        };
    }

    /// Feed the per-KIND last-selection memory from the current rack
    /// selection (called each frame and after session loads — the
    /// editor's note entry stamps these, never raw ins_sel, so a SID
    /// channel always gets an S## and a PCM channel an I##/P##).
    pub fn noteInsSelection(self: *State) void {
        // M27: the stamp must speak the SECTION on screen. This is the
        // once-a-frame hook every path already calls (the live loop and
        // the dump boots alike), so it is where the cursor is walked
        // back into the section that is actually drawn — otherwise a
        // sample-mode song stamps I01 while the rack shows P##.
        self.syncRackSel();
        if (self.ins_sel >= self.insCount()) return;
        const base = self.sidBase();
        if (self.ins_sel >= base) {
            if (self.ins_sel < base + self.sid_pool.len)
                self.last_sid_sel = self.ins_sel // S## stamps SD cells
            else
                self.last_swm_sel = self.ins_sel; // W## stamps SWM cells
        } else if (self.ins_sel < self.itInsCount()) {
            self.last_ins_sel = self.ins_sel;
        } else {
            self.last_smp_sel = self.ins_sel;
        }
    }

    /// WHAT AN IT COLUMN'S INS BYTE NAMES, as a rack index: an I## in a song
    /// with instruments, a P## in one with samples (the bit playback reads).
    /// The last one of THAT list; null = none was ever picked there, and a
    /// note gets no number. The typed note, SET INSTRUMENT, the preview and
    /// the footer all ask here.
    pub fn pcmHand(self: *const State) ?usize {
        const m = self.module orelse return null;
        return if (m.flags.instruments) self.last_ins_sel else self.last_smp_sel;
    }

    /// What JAM plays and `;` `'` step: the slot under the rack's cursor. On
    /// the other pages it is the number in hand when the rack stands on one of
    /// the two IT lists, so that the grid plays what its footer says.
    pub fn jamSel(self: *const State) usize {
        if (self.page() == .instruments or self.ins_sel >= self.sidBase()) return self.ins_sel;
        // (none yet: the rack is on the list this song's cells do not name)
        return self.pcmHand() orelse self.firstSounding(self.module.?.flags.instruments) orelse self.ins_sel;
    }

    /// `;` AND `'`: the next number, inside its list (XXXV.3). On the grid that
    /// is the number a note typed in this column gets, the one the footer
    /// shows; in JAM and on every other page what the piano plays. The rack
    /// turns to it. False = this column has no list.
    pub fn stepHand(self: *State, dir: i2) bool {
        const chan = self.cursor_chan;
        const at: usize = if (self.page() != .pattern or !self.edit_mode)
            self.jamSel()
        else if (self.colSwTrack(chan) != null)
            self.last_swm_sel orelse self.secBase(.bank)
        else switch (self.colKindOf(chan)) {
            .it => self.jamHand(),
            .sd => self.last_sid_sel orelse self.firstFilledPool() orelse self.sidBase(),
            .syn, .dusk => blk: {
                const dust = self.dustSlotOf(chan);
                const slot = dust orelse self.duskSlotOf(chan).?;
                // the strip goes to that slot: the piano plays it there
                if (dust != null) self.dust_slot = @intCast(slot) else self.dusk_slot = @intCast(slot);
                const sec: RackSec = if (dust != null) .dust else .dusk;
                break :blk self.secBase(sec) + self.patchFor(if (dust != null) .dust else .dusk, slot) - 1;
            },
        };
        const sec = self.secOf(at);
        const n = self.secSlots(sec);
        if (n == 0) return false;
        const base = self.secBase(sec);
        const i = @min(at -| base, n - 1);
        self.selectSlot(base + if (dir > 0) @min(i + 1, n - 1) else i -| 1);
        if (self.page() == .pattern and self.edit_mode) switch (sec) {
            .dust => self.picks.look(.{ .bank = .dust, .patch = @intCast(self.ins_sel - base + 1) }),
            .dusk => self.picks.look(.{ .bank = .dusk, .patch = @intCast(self.ins_sel - base + 1) }),
            else => {},
        };
        self.noteInsSelection();
        return true;
    }

    /// The IT number in hand; before one was picked the first that sounds.
    fn jamHand(self: *const State) usize {
        const m = self.module orelse return self.ins_sel;
        return self.pcmHand() orelse self.firstSounding(m.flags.instruments) orelse
            self.secBase(if (m.flags.instruments) .iti else .smp);
    }

    fn firstSounding(self: *const State, ins: bool) ?usize {
        const m = self.module orelse return null;
        if (ins) {
            for (0..m.instruments.len) |i| if (self.insSounds(i)) return i;
        } else for (m.samples, 0..) |*s, i| if (!s.isBlank()) return self.itInsCount() + i;
        return null;
    }

    /// Does one of its keys play a sample that is there?
    fn insSounds(self: *const State, i: usize) bool {
        const m = self.module.?;
        for (m.instruments[i].note_map) |e|
            if (e.sample != 0 and e.sample <= m.samples.len and !m.samples[e.sample - 1].isBlank()) return true;
        return false;
    }

    /// THE SOUNDS SWITCH HAS TURNED, and cells name the other list now: the
    /// hand and the rack land on a slot of it that sounds. Its own last one
    /// first (`own`; a seed has just made them all, so there it does not
    /// count), then the one that goes with what was in hand: the I## that
    /// plays the P##, the P## that the I## plays.
    pub fn landSounds(self: *State, own: bool) void {
        const m = self.module orelse return;
        const n_ins = self.itInsCount();
        const at = if (m.flags.instruments) blk: {
            if (own) if (self.last_ins_sel) |i| if (i < n_ins and self.insSounds(i)) break :blk i;
            if (self.last_smp_sel) |s| for (0..n_ins) |i| {
                if (m.instruments[i].note_map[60].sample == s - n_ins + 1 and self.insSounds(i)) break :blk i;
            };
            break :blk self.firstSounding(true) orelse {
                self.last_ins_sel = 0; // none there yet: I01, as a new song has it
                return;
            };
        } else blk: {
            const sounds = struct {
                fn f(mod: *const itf.Module, i: usize) bool {
                    return i < mod.samples.len and !mod.samples[i].isBlank();
                }
            }.f;
            if (self.last_smp_sel) |s| if (sounds(m, s - n_ins)) break :blk s;
            if (self.last_ins_sel) |i| if (i < n_ins) {
                const p = m.instruments[i].note_map[60].sample;
                if (p != 0 and sounds(m, p - 1)) break :blk n_ins + p - 1;
            };
            break :blk self.firstSounding(false) orelse {
                self.last_smp_sel = n_ins;
                return;
            };
        };
        const sec = self.secOf(at);
        // a SID or a synth list on the page stays there, this one waits
        if (self.rack_sec == .iti or self.rack_sec == .smp) {
            if (self.ins_sel != at) self.ins_focus = .rack;
            self.selectSlot(at);
        } else self.sec_sel[@intFromEnum(sec)] = @intCast(at - self.secBase(sec));
        if (m.flags.instruments) self.last_ins_sel = at else self.last_smp_sel = at;
    }

    /// Seed the chord selector from the selected instrument's own
    /// default-chord byte (s39) — so the CHORD COLUMN shows the chord
    /// its arp $7F will actually run. A zero (or out-of-range) byte
    /// names nothing and the last pick stays. Callers decide WHEN
    /// (selection moves, dump boot) — this only says WHAT.
    pub fn seedChordSel(self: *State) void {
        const inst = self.swiSel() orelse return;
        const def = inst.data[swinst.OFF_DEF_CHORD];
        if (def < 1 or def > chordedit.MAX_CHORD) return;
        self.chord_ed.chord = def;
        const cv = chordedit.view(self.chords_view, def);
        self.chord_ed.row = @min(self.chord_ed.row, cv.entries.len);
    }

    /// The instrument number note entry writes for a channel kind:
    /// SD = 1-based .swi pool index (SW window $01-$3E), IT = the
    /// instrument/sample number of the last PCM-kind selection.
    /// 0 = nothing to stamp.
    pub fn stampFor(self: *const State, kind: patedit.ColKind) u8 {
        switch (kind) {
            // XIII/XIV: which patch a SYN or DUSK column stamps depends
            // on WHICH column it is — `stampForChan` is the one that
            // knows.
            .syn, .dusk => return 0,
            .sd => {
                // NO SELECTION YET IS NOT "NO INSTRUMENT" (s82, m64's
                // report: "I enter C-5 and it does not make a sound").
                // The rack keeps a LAST selection PER KIND, and before
                // the S## section has ever been visited there is no
                // last — so a duet that loaded a `.swi` on the command
                // line typed silent notes into its SID columns forever.
                // The fallback is the first pool slot that HOLDS
                // something, which is the same "first filled" reasoning
                // every other slot road uses; the moment a real
                // selection happens it wins.
                const idx = self.last_sid_sel orelse self.firstFilledPool() orelse return 0;
                const base = self.sidBase();
                if (idx < base or idx >= base + self.sid_pool.len) return 0;
                return @intCast(@min(idx - base + 1, 0x3E));
            },
            .it => {
                // the rail is the BYTE's, not IT's old editor ceiling of
                // 99: VII.2 made this column hex and VIII.3 gave both IT
                // namespaces $FF slots, so clamping at 99 stamped `63`
                // for every selection above it (the `.len` triage, one
                // clamp over — the number was right, the rail was stale)
                const idx = self.pcmHand() orelse return 0;
                const it_ins = self.itInsCount();
                return @intCast(@min(if (idx < it_ins) idx + 1 else idx - it_ins + 1, 0xFF));
            },
        }
    }

    /// The 1-based W## bank number SWM-cell entry stamps (0 = none).
    pub fn stampForSw(self: *const State) u8 {
        const idx = self.last_swm_sel orelse return 0;
        const wbase = self.sidBase() + self.sid_pool.len;
        if (idx < wbase or idx >= self.insCount()) return 0;
        return @intCast(@min(idx - wbase + 1, 0x3E));
    }

    /// Is the rack cursor on a W## — the module's own bank, the only
    /// entries that stand in front of THE CHORD FACE (IV.4)?
    pub fn swiSelIsBank(self: *const State) bool {
        const wbase = self.sidBase() + self.sid_pool.len;
        return self.ins_sel >= wbase and self.ins_sel < self.insCount();
    }
};

/// THE BODY (XXVIII A5, m64: *"We win even 2 more terminal rows for
/// content!"*): the header band is rows 0-1 and the footer band is the
/// last row — no rule under the one or over the other, the band tint
/// alone frames. Every page's content starts at BODY_TOP and may run to
/// `h - FOOT_ROWS - 1`; a page's `▸` hint line sits on `h - 2`.
pub const BODY_TOP: usize = 2;
pub const FOOT_ROWS: usize = 1;
pub const PATTERN_TOP: usize = BODY_TOP; // the channel header line
pub const CHAN_W: usize = 15; // "C-5 01 v64 A08" + 1 gap — the FULL face
/// THE CHANNEL METERS (XXVIII B3, m64: *"That is tracker! A horizontal
/// meter!"*): the row under the channel labels, one 1/8-block level bar
/// per column. A7 cleared the label row's dotted rule and A5's two rows
/// paid for this one.
pub const METER_ROW: usize = PATTERN_TOP + 1;
const ROWS_TOP: usize = PATTERN_TOP + 2; // labels, then the meters, then the rows

/// THE ORDER RAIL (XXVIII B1, m64 s168: "lets go with slim" — "orderlist
/// above a master out"): four columns at the pattern page's right edge.
/// At his 99x27 split the FULL face leaves five columns of slack, so the
/// rail costs no channel there; ALT+R folds it away everywhere else.
pub const RAIL_W: usize = 4;

pub fn railWidth(st: *const State, cols: usize) usize {
    if (st.rail_folded or st.module == null or st.swmView() != null or cols < 60) return 0;
    return RAIL_W;
}

pub fn channelsThatFit(st: *const State, cols_in: usize) usize {
    const cols = cols_in - railWidth(st, cols_in);
    const w = st.col_view.width();
    if (cols < 5 + w) return 1;
    return @max(1, (cols - 5) / w);
}

pub fn visibleChans(st: *const State, cols: usize) usize {
    const cap = channelsThatFit(st, cols);
    if (st.chan_scroll >= st.used_chans) return 1;
    return @min(cap, st.used_chans - st.chan_scroll);
}

/// SPLIT (F4) — see the block comment in sid/rig.zig, which owns the
/// arithmetic so it can be unit-tested away from movy. This is the
/// adapter: only an IT grid with live chips has a block worth pinning.
pub const Layout = sidrig.Layout;

pub fn layout(st: *const State, cols: usize) Layout {
    const cap = channelsThatFit(st, cols);
    const on = st.split and st.module != null and st.swmView() == null;
    return sidrig.splitLayout(&st.rig, on, st.chan_scroll, st.pin_scroll, st.used_chans, cap);
}

pub fn patternHeight(rows: usize) usize {
    return if (rows > ROWS_TOP + FOOT_ROWS) rows - ROWS_TOP - FOOT_ROWS else 1;
}

/// The row the view centers on: the playhead when following, else the cursor.
fn focusRow(st: *const State) usize {
    // THE FOLLOW ANCHOR on the pure SWM grid (M26). With the columns at
    // their own lengths there is no single playhead row to center on, so
    // the view follows the track UNDER THE CURSOR — the one you are
    // working on, and the only choice that stays still while every other
    // column changes phrase at its own moment. A column showing a phrase
    // it is not playing has no playhead to follow, so it yields to
    // track 0's mirror.
    if (st.swmView() != null) {
        if (!st.playing or !st.follow) return st.cursor_row;
        const t = @min(st.cursor_chan, swmod.MAX_TRACKS - 1);
        return if (swTrackLive(st, t)) st.swm_rows[t] else st.play_row;
    }
    if (st.playing and st.follow and st.play_pattern == st.pattern_idx) {
        // POLY: follow the longest block's transport (the anchor) — the
        // shorter blocks' bright laps gather around it by construction
        return if (st.polyOn()) polyAnchor(st) else st.play_row;
    }
    return st.cursor_row;
}

pub fn firstVisibleRow(st: *const State, visible: usize) usize {
    if (st.n_rows <= visible) return 0;
    const focus = @min(focusRow(st), st.n_rows - 1);
    const half = visible / 2;
    if (focus <= half) return 0;
    return @min(focus - half, st.n_rows - visible);
}

// ------------------------------------------------------------------- text

/// Rows 0-2: title bar, song line, separator — shared by both pages.
pub fn drawHeader(c: *TextCanvas, st: *const State) void {
    const w = c.w;
    var buf: [192]u8 = undefined;
    var abuf: [24]u8 = undefined;

    // title bar — the DUET wordmark, pink like nothing else. The
    // version is the SHORT form (src/version.zig): identity, not news.
    c.fillRow(0, theme.text, theme.header_bg);
    c.putStr(1, 0, "DUET", theme.accent_pink, theme.header_bg);
    c.putStr(6, 0, version.BAR, theme.text_dim, theme.header_bg);
    const tagline: []const u8 = switch (st.page()) {
        .project => "SONG SETUP",
        .song => "ARRANGE",
        .song_swm => "SID ARRANGE",
        .pattern => if (st.edit_mode) "EDIT" else "JAM",
        .instruments => "",
        .mixer => "THE MASTER CONSOLE",
        .mixer_fx => if (st.fx_face == 0)
            "SENDS: A DELAY  B REVERB  C CHORUS  D DRIVE"
        else
            "FX AND RETURN SETTINGS",
        .visualizer => "NEON FLOOR",
    };
    // THE RIGHT SIDE GOES DOWN FIRST, AND THE TAGLINE YIELDS TO IT
    // (s62). Both used to be right-/left-aligned against the WINDOW with
    // nothing between them, so a long receipt landed INSIDE the tagline:
    // `:: IMPULSE//SID TERMINAL TRACKGRID: no IT song beside this…`. It
    // is the footer's collision one bar up (GOTCHAS § Verifying the UI).
    // A transient status is the only NEWS on this row, so it wins whole
    // and the tagline is DROPPED rather than half-overwritten — it is an
    // identity line, and it comes straight back when the status expires.
    var right_x: usize = w;
    // transient status (keymap reload etc.) wins the right side
    if (st.status()) |msg| {
        // white so transients stand out; PINK for the safety confirms
        // XXVIII D4: in, held, dimmed to the furniture — on the clock
        const col = st.statusColour();
        // CLIP, never drop: a receipt too long for this terminal used to
        // draw nothing at all, which is the worst of the three answers.
        // (VIII.6 — the same fix as the buffer it comes out of.) The
        // clip is against the WORDMARK, not the window: at 80 columns a
        // long receipt used to start at column 3 and print `DUETGRID: a
        // duet is ONE grid…`.
        const room = statusRoom(w);
        const shown = msg[0..@min(msg.len, room)];
        if (shown.len > 0) {
            right_x = w - shown.len - 1;
            c.putStr(right_x, 0, shown, col, theme.header_bg);
        }
    } else {
        const audio_s = if (st.audio_rate > 0)
            (std.fmt.bufPrint(&abuf, "{d}Hz", .{st.audio_rate}) catch "ERR")
        else
            "OFF";
        // THE CPU METER (s64) joins the rig's own status chips: what
        // PLAYBACK costs, as a share of the audio callback's budget —
        // 100 % is the dropout line, and the number goes hot before it.
        // Only when a device is actually running: with no callback there
        // is no load to report, and a permanent `CPU 0%` would read as
        // an answer rather than as silence.
        var cbuf: [12]u8 = undefined;
        const cpu_s: []const u8 = if (st.audio_rate > 0)
            (std.fmt.bufPrint(&cbuf, "  CPU {d}%", .{
                @min(st.cpu_pct, @as(u16, 999)),
            }) catch "")
        else
            "";
        const status_s = std.fmt.bufPrint(&buf, "KITTY {s}  AUDIO {s}{s}", .{
            if (st.kitty) "ON" else "OFF",
            audio_s,
            cpu_s,
        }) catch "";
        if (status_s.len + 1 < w) {
            right_x = w - status_s.len - 1;
            c.putStr(right_x, 0, status_s, theme.text, theme.header_bg);
            // ... and the number alone takes the warning colour, so a
            // busy rig is visible from across the room without reading
            if (cpu_s.len > 0 and st.cpu_pct >= theme.CPU_WARN_PCT) {
                const col = if (st.cpu_pct >= theme.CPU_HOT_PCT)
                    theme.accent_pink
                else
                    theme.sid_hdr;
                c.putStr(right_x + status_s.len - cpu_s.len + 2, 0, cpu_s[2..], col, theme.header_bg);
            }
        }
    }
    // THE TRANSPORT GLYPH (XXVIII A4): the state reads before the words
    // — ■ stopped, ▶ playing, ● playing with EDIT on (recording). It
    // leads whatever holds the right side, status or the rig cluster.
    if (right_x >= 13) {
        const glyph: u21, const gcol = if (!st.playing)
            .{ 0x25A0, theme.text_dim } // ■
        else if (st.edit_mode and st.page() == .pattern)
            .{ 0x25CF, theme.accent_pink } // ●
        else
            .{ 0x25B6, theme.accent_hot }; // ▶
        right_x -= 2;
        c.put(right_x, 0, glyph, gcol, theme.header_bg);
    }
    // the place, always here; only news that needs these columns takes them for its seconds
    const place = whereami.Place.of(st);
    if (whereami.CHIP_X + whereami.chipW(place) <= right_x) {
        const here = whereami.chip(c, whereami.CHIP_X, 0, place);
        if (here + 1 + tagline.len + 1 <= right_x)
            c.putStr(here + 1, 0, tagline, theme.text_dim, theme.header_bg);
    }

    // song line: name left; the right side is per-view IDENTITY with a
    // transport prefix that joins only while the song RUNS (m64's
    // session-12 trim — ORD/ROW are meaningless stopped, the inventory
    // counts live on the instruments page, and the pink footer clock is
    // the third playing-only voice)
    c.fillRow(1, theme.text, theme.header_bg);
    c.putStr(2, 1, "SONG", theme.text_dim, theme.header_bg);
    var left: usize = 7; // where the song's name ends
    if (st.swmView()) |sm| {
        const name = if (st.swm_path orelse st.module_path) |p| std.fs.path.basename(p) else "(swm)";
        c.putStr(7, 1, name, theme.text_bright, theme.header_bg);
        c.putStr(8 + name.len, 1, swmod.authorTrim(&sm.header), theme.text_dim, theme.header_bg);
        left += name.len;
    } else if (st.module) |m| {
        const name = if (m.name.len > 0) m.name else if (st.module_path) |p|
            std.fs.path.basename(p)
        else
            "(unnamed)";
        c.putStr(7, 1, name, theme.text_bright, theme.header_bg);
        left += name.len;
        if (st.swm != null) { // M8 co-playback: a SWM rides the IT clock
            c.putStr(8 + name.len, 1, "+SWM", theme.sid_hdr, theme.header_bg);
            left += 5;
        }
    } else {
        c.putStr(7, 1, "<none - pass a .it file>", theme.text_bright, theme.header_bg);
    }
    // THE MODE BADGE (s42): which of m64's four file modes this
    // session IS — always visible, at the identity row's right edge
    // where a transient status can never cover it
    const mode_s = st.fileMode().label();
    c.putStr(w - mode_s.len - 1, 1, mode_s, theme.mode_badge, theme.header_bg);
    const info = headerInfo(st, &buf);
    // the clipboard's chip takes the room the name and the info leave, and
    // gives way before either does
    const chip = clipChip(st, w -| (left + 1 + info.len + mode_s.len + 3), buf[info.len..]);
    const pinfo = buf[0 .. info.len + chip.len];
    if (pinfo.len + mode_s.len + 3 < w)
        c.putStr(w - pinfo.len - mode_s.len - 3, 1, pinfo, theme.text, theme.header_bg);
}

/// The columns a status message has in a window this wide: all but the
/// wordmark's.
pub fn statusRoom(w: usize) usize {
    return w -| 11;
}

/// The song line's right side: `[ORD aa/bb ROW rr  ]identity`. ORD and
/// ROW are HEX (s178, m64): the SONG pages' ORD/POS columns, the grids'
/// row numbers and the PAT chip beside them all count in hex.
fn headerInfo(st: *const State, buf: []u8) []const u8 {
    var used: usize = 0;
    // THE PURE SWM GRID HAS NO "PAT" CHIP, on purpose (m64, s25): the
    // columns ARE the patterns and every header wears its own phrase
    // caption — one global number would be a lie the captions correct.
    // The badge speaks module facts instead; SUBT counts 1-based, like
    // the SWM SONG face's picker and everything else SW-numbered.
    if (st.swmView()) |sm| {
        if (st.playing) {
            const s = std.fmt.bufPrint(buf[used..], "ORD {X:0>2} ROW {X:0>2}  ", .{
                st.play_order, st.play_row,
            }) catch return buf[0..used];
            used += s.len;
        }
        const s = std.fmt.bufPrint(buf[used..], "SID-WIZARD {d}x  SUBT {d}/{d}", .{
            sm.header.fspeed, @as(usize, st.swm_subtune) + 1, sm.subtuneCount(),
        }) catch return buf[0..used];
        return buf[0 .. used + s.len];
    }
    if (st.playing) {
        const total: usize = if (st.module) |m| m.orders.len else 0;
        const s = std.fmt.bufPrint(buf[used..], "ORD {X:0>2}/{X:0>2} ROW {X:0>2}  ", .{
            st.play_order, total, st.play_row,
        }) catch return buf[0..used];
        used += s.len;
    }
    const id = switch (st.page()) {
        // the musical pages: edit target + the clock (live while
        // playing). The pure SWM grid never reaches this switch — the
        // early return above owns it, PAT-chip-free.
        .pattern, .song, .mixer, .mixer_fx => std.fmt.bufPrint(buf[used..], "PAT {X:0>2}/{X:0>2}  SPD {d} BPM {d}", .{
            st.pattern_idx,                                      st.pat_used,
            if (st.playing) st.live_speed else defaultSpeed(st), if (st.playing) st.live_tempo else defaultTempo(st),
        }) catch "",
        // the rack's own vocabulary: pool inventory (W only in co-play)
        .instruments => blk: {
            const i_n: usize = if (st.module) |m| m.instrumentCount() else 0;
            const p_n: usize = if (st.module) |m| m.sampleCount() else 0;
            const s = std.fmt.bufPrint(buf[used..], "I {d:0>2}  P {d:0>2}  S {d:0>2}", .{
                i_n, p_n, st.poolUsed(),
            }) catch "";
            var l = s.len;
            if (st.swm) |sm| {
                const ws = std.fmt.bufPrint(buf[used + l ..], "  W {d:0>2}", .{
                    sm.instrumentCount(),
                }) catch "";
                l += ws.len;
            }
            break :blk buf[used .. used + l];
        },
        // the SID arrange face names the subtune it is showing
        .song_swm => blk: {
            const sm = st.swm orelse break :blk "";
            break :blk std.fmt.bufPrint(buf[used..], "SUBTUNE {d}/{d}  {d} TRACKS", .{
                @min(st.sub_view, sm.subtuneCount() -| 1) + 1,
                sm.subtuneCount(),
                sm.tracks(),
            }) catch "";
        },
        // the cockpit and the neon floor speak for themselves
        .project, .visualizer => "",
    };
    var end = used + id.len;
    // THE MARK's chip (XII) — there only while a block is, and the WORD
    // carries the phase: MARKING still follows the cursor, MARK is held.
    // Both numbers name their unit, because a bare "4x1" says nothing
    // about what it counts.
    if (st.page() == .pattern) {
        if (if (st.sel.on) st.sel.rect(st.selGrid()) else null) |r| {
            const s = std.fmt.bufPrint(buf[end..], "  {s} {d} ROWS x {d} CH", .{
                if (st.sel.following) "MARKING" else "MARK",
                r.rows(),
                r.chans(),
            }) catch "";
            end += s.len;
        }
    }
    return buf[0..end];
}

/// WHAT ALT+P WOULD PASTE (XXXIV.3), from whichever DUET copied it: "CLIP
/// W03 BASS", "SW CLIP P13 00-05 4 CH x 6". Nothing copied, no chip.
///
/// ONE slot, never both: while a block is up the grid itself is showing you
/// its size, so the clipboard takes the seat only when there is nothing
/// marked to contradict it. The DIALECT leads (XII.5): five kinds of column
/// can feed the clipboard, and a clip's columns are not on screen.
///
/// ... and since XII.6 the paste CROSSES a kind wall instead of refusing at
/// it, so on a column that will not take this block whole the chip says so
/// one key early, and names the OTHER verb (XII.7) while the choice is still
/// open: the paste lands the notes, the translate brings the effects too.
///
/// The longest of its spellings that fits `room` columns.
fn clipChip(st: *const State, room: usize, buf: []u8) []const u8 {
    const h = if (st.clip) |*c| c else return "";
    if (st.page() != .pattern and st.page() != .instruments) return "";
    const at = clipfile.text(&h.at);
    var short: []const u8 = "";
    var long_buf: [64]u8 = undefined;
    var long: []const u8 = "";
    const from = std.meta.stringToEnum(fxacross.Dialect, clipfile.text(&h.kind));
    if (st.page() == .pattern) {
        if (st.sel.on and st.sel.rect(st.selGrid()) != null) return "";
        if (from) |d| {
            const col = st.cursorCol();
            const key, const verb = switch (patsel.landsOn(
                .{ .kind = d.sendKind(), .sw = d == .swm },
                st.selGrid().kindOf(col),
                st.colSwTrack(col) != null,
            )) {
                .whole => .{ "", "" },
                // s139f: SD and SW are kin — the notes and the effects
                // land, the instrument does not
                .sid_kin => blk: {
                    short = " -> NOTES + FX";
                    break :blk .{ st.key(.block_set_ins), "SETS THE INSTRUMENT" };
                },
                .notes => blk: {
                    short = " -> NOTES ONLY";
                    break :blk .{ st.key(.block_translate), "TRANSLATES" };
                },
            };
            long = if (key.len == 0) short else std.fmt.bufPrint(&long_buf, "{s}, {s} {s}", .{ short, key, verb }) catch short;
        }
    }
    const room_buf = buf[0..@min(room, buf.len)];
    if (from) |d| {
        return std.fmt.bufPrint(room_buf, "  {s} CLIP {s} {s}{s}", .{ d.word(), at, clipfile.text(&h.size), long }) catch
            std.fmt.bufPrint(room_buf, "  {s} CLIP {s}{s}", .{ d.word(), at, short }) catch
            std.fmt.bufPrint(room_buf, "  CLIP {s}", .{at}) catch "";
    }
    if (h.ringOf()) |ring| switch (clipitem.whatOf(ring)) {
        .part => |p| return partChip(h, p, room_buf),
        else => {},
    };
    const nm = clipfile.text(&h.name);
    return std.fmt.bufPrint(room_buf, "  CLIP {s} {s}", .{ at, nm[0..@min(nm.len, 26)] }) catch
        std.fmt.bufPrint(room_buf, "  CLIP {s}", .{at}) catch "";
}

/// ... and one table or chord: "CLIP W03 PULSE BASS  4 rows  88 00 00  10 40
/// 00". Two tables of one instrument look alike without their rows.
fn partChip(h: *const clipfile.Header, p: tabclip.Part, buf: []u8) []const u8 {
    var nb: [48]u8 = undefined;
    var n = (std.fmt.bufPrint(buf, "  CLIP {s}", .{clipitem.called(h, &nb)}) catch
        return std.fmt.bufPrint(buf, "  CLIP {s}", .{clipfile.text(&h.at)}) catch "").len;
    n += (std.fmt.bufPrint(buf[n..], "  {s}", .{clipfile.text(&h.size)}) catch return buf[0..n]).len;
    const some = tabclip.whole(p, clipfile.text(&h.name), @min(CHIP_ROWS, buf.len - n -| 2));
    if (some.len == 0) return buf[0..n];
    n += (std.fmt.bufPrint(buf[n..], "  {s}", .{some}) catch return buf[0..n]).len;
    return buf[0..n];
}

/// Three rows of a table: the header is the song's line too.
const CHIP_ROWS = 28;

fn defaultSpeed(st: *const State) usize {
    return if (st.module) |m| m.speed else 6;
}
fn defaultTempo(st: *const State) usize {
    return if (st.module) |m| m.tempo else 125;
}

/// The pink playback clock: "m:ss" on the footer's right edge, every
/// page, only while the song RUNS. Returns the width consumed so the
/// caller starts its own right-aligned footer content left of it (the
/// JAM badge keeps its inverted block and slides over — both visible;
/// m64's session-12 ratification).
pub fn drawTimeChip(c: *TextCanvas, st: *const State) usize {
    if (!st.playing) return 0;
    var buf: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}:{d:0>2}", .{
        st.play_secs / 60, st.play_secs % 60,
    }) catch return 0;
    if (s.len + 2 > c.w) return 0;
    c.putStr(c.w - s.len - 1, c.h - 1, s, theme.accent_pink, theme.header_bg);
    return s.len + 1;
}

/// THE FOOTER'S RIGHT-HAND CAPTION, and the guard it never had: every
/// page right-aligned its `[page: keys]` tag against the WINDOW and
/// nothing checked the KEY HINT already occupying the left of the same
/// row. At 120 columns the song page's tag landed one column inside it
/// and drew `^UP/DLEFT/RIGHT cross to the channels` — the s49 help
/// column collision, one bar down (GOTCHAS § Verifying the UI).
///
/// `left_len` is what the caller already wrote from column 1 (the key
/// hint on most pages, the slot hint on the mixer) and `tw` is
/// `drawTimeChip`'s width. A caption that cannot clear it by a space is
/// DROPPED rather than cut: it is a hint, not a receipt, and half a key
/// list reads as a whole one. Returns the column it used, or null.
pub fn drawFooterTag(
    c: *TextCanvas,
    tag: []const u8,
    left_len: usize,
    tw: usize,
) ?usize {
    if (tag.len == 0) return null;
    if (tag.len + tw + 2 > c.w) return null;
    const x = c.w - tag.len - 1 - tw;
    if (x <= left_len + 1) return null; // would touch or overlap the hint
    c.putStr(x, c.h - 1, tag, theme.text_dim, theme.header_bg);
    return x;
}

/// ... and on the pages `^P` has a list for (XXXIV.2b), with that key in
/// front of it. The longest that clears the hint: both, both short, the page's
/// own words, the key alone.
pub fn drawCommandsTag(c: *TextCanvas, tag: []const u8, left_len: usize, tw: usize) void {
    const ALL = "^P ALL commands";
    const SHORT = "^P ALL";
    var buf: [80]u8 = undefined;
    if (tag.len > 0) {
        for ([_][]const u8{ ALL, SHORT }) |key| {
            const both = std.fmt.bufPrint(&buf, "{s}  {s}", .{ key, tag }) catch continue;
            if (drawFooterTag(c, both, left_len, tw) != null) return;
        }
    }
    for ([_][]const u8{ tag, ALL, SHORT }) |one|
        if (drawFooterTag(c, one, left_len, tw) != null) return;
}

pub fn drawText(c: *TextCanvas, st: *const State) void {
    const w = c.w;
    const h = c.h;
    var buf: [192]u8 = undefined;

    drawHeader(c, st);

    // channel header (with scroll indicators); unity grid appends the
    // three SW tracks after the IT channels
    const lay = layout(st, w);
    const vis = lay.total();
    const cw = st.col_view.width();
    const unity_it = if (st.unityOn()) st.unityItChans() else st.used_chans;
    if (st.chan_scroll > 0) c.put(2, PATTERN_TOP, '<', theme.accent_hot, theme.bg);
    var col: usize = 0;
    var lbuf: [5]u8 = undefined;
    while (col < vis) : (col += 1) {
        const view_col = lay.colAt(col);
        const chan_opt = st.colChan(view_col);
        const sw_track = chan_opt == null and st.module != null and st.swmView() == null;
        const chan = chan_opt orelse view_col;
        const sid = chan_opt != null and st.isSidChan(chan);
        // SID columns wear their CHIP and VOICE ("2:1"), not their
        // channel number: with the fixed home the number is an
        // implementation detail, and with up to four chips the chip is
        // what you actually need to read off the header.
        //
        // An SW track column additionally wears the PHRASE it stands in
        // ("SW01:03" / "1:2:03") — the tracks walk their orderlists
        // independently, so three columns are three different places in
        // the song, and until s25 only the SWM SONG matrix would say
        // which. swm_ptns is the same per-track source the rows draw
        // from, so the caption follows the transport in FOLLOW mode and
        // the matrix's ENTER when browsing.
        const sw_col_track: ?usize = if (sw_track)
            view_col - unity_it
        else if (chan_opt == null)
            view_col // the pure .swm grid
        else
            null;
        const label = if (sw_col_track) |trk|
            swTrackLabel(st, trk, &buf)
        else
            st.rig.label(@intCast(chan), &lbuf);
        const color = if (chan_opt != null and chan == st.cursor_chan)
            theme.accent_hot
        else if (chan_opt == null and view_col == st.cursor_chan)
            theme.accent_hot
        else if (sid or sw_track or chan_opt == null)
            theme.sid_hdr
        else
            theme.chan_hdr;
        // the label alone (XXVIII A7, m64: "CH1      "): the dotted rule
        // that ran to the gap is gone — the row is B3's meter's to share
        c.putStr(4 + col * cw, PATTERN_TOP, label, color, theme.bg);
        if (sw_col_track) |trk| {
            if (st.swm) |sm| {
                // the FULL face only: at 7 wide the caption IS the
                // column and neighbours would touch; a glance face
                // keeps the glance
                if (cw >= 10 and trk < swmod.MAX_TRACKS) {
                    const pidx = st.swm_ptns[trk];
                    if (pidx < sm.patterns.len) {
                        var cb: [5]u8 = undefined;
                        // 1-based, the SWM SONG matrix's own numbers
                        const cap = std.fmt.bufPrint(&cb, ":{X:0>2}", .{pidx + 1}) catch "";
                        const ll = std.mem.trimRight(u8, label, " ").len;
                        c.putStr(4 + col * cw + ll, PATTERN_TOP, cap, theme.sw_phrase, theme.bg);
                        // ...and HOW MANY ROWS that phrase has (M26).
                        // The chip is metadata about the column, so it
                        // sits quietly at the far end of the dotted rule
                        // and the caption keeps the eye. FULL face only:
                        // the narrow ones have no room, and there the
                        // end rule in the grid carries the number.
                        const plen = sm.patterns[pidx].len();
                        var lb2: [4]u8 = undefined;
                        const ls = std.fmt.bufPrint(&lb2, "{X}", .{plen}) catch "";
                        const chip_w = ls.len + 1; // the arrow is one cell
                        if (cw >= CHAN_W and plen > 0 and
                            ll + cap.len + 1 + chip_w <= cw - 1)
                        {
                            const cx = 4 + col * cw + cw - 1 - chip_w;
                            c.put(cx, PATTERN_TOP, '↕', theme.phrase_len, theme.bg);
                            c.putStr(cx + 1, PATTERN_TOP, ls, theme.phrase_len, theme.bg);
                        }
                    }
                }
            }
        }
        // the pin's seam: a rule down the header so the block reads as
        // pinned rather than as the next columns of the song
        if (lay.isSeam(col) and col > 0)
            c.put(4 + col * cw - 1, PATTERN_TOP, '│', theme.sep, theme.bg);
    }
    // '>' only when the SCROLLING side has more to reach; the pinned
    // block is never "off to the right", it is already here. With a pin
    // it takes the SEAM's cell rather than a column of its own — the
    // rule and the "there is more song this way" mark are the same
    // statement about the same boundary.
    if (st.chan_scroll + lay.left < lay.scroll_end) {
        const xr = @min(
            4 + lay.left * cw - @as(usize, if (lay.n_pinned > 0) 1 else 0),
            w - 1,
        );
        c.put(xr, PATTERN_TOP, '>', theme.accent_hot, theme.bg);
    }

    drawMeterRow(c, st, lay);
    drawRail(c, st, 4 + vis * cw);

    // pattern rows
    const visible = patternHeight(h);
    const first = firstVisibleRow(st, visible);
    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const row = first + i;
        if (row >= st.n_rows) break;
        drawPatternRow(c, st, ROWS_TOP + i, row, lay);
    }

    // footer: key hint left; right side outward-in — the pink JAM flag
    // (m64: the mode must never be a guess), the live view state, then
    // the per-kind LAST instruments the editor stamps (;/' feed these)
    //
    // THE HEADER SAYS WHAT YOU HAVE OPEN, THE FOOTER WHAT YOU ARE DOING
    // TO IT (s62, m64: *"we already show the mode in top right!"*). This
    // corner used to spell the SESSION SHAPE out in prose — "IT song
    // playback", "[SID-Wizard playback]", "[co-play: UNITY grid]" — and
    // every word of that but the view name is the MODE BADGE's job:
    // [DUET]/[CO]/[SWM]/[IT] sits at the identity row's right edge
    // permanently, where a transient status can never cover it. What is
    // left is the state that lives ONLY here: whether the cursor
    // FOLLOWS the transport, and — in co-play, the one session with two
    // halves to look at — which GRID you are looking through. Both are
    // quiet label+value chips, because JAM stays the only inverted thing
    // on the bar: that look means "this changes what your keys do".
    c.fillRow(h - 1, theme.text, theme.header_bg);
    c.putStr(1, h - 1, st.keyHint(), theme.text, theme.header_bg);
    var rx = w -| 1;
    rx -|= drawTimeChip(c, st); // pink playback clock owns the corner
    if (!st.edit_mode) {
        rx -|= 5;
        c.putStr(rx, h - 1, " JAM ", theme.bg, theme.accent_pink);
        rx -|= 1;
    }
    // ... and neither chip may write into the key hint on the left of
    // the same row (the drawFooterTag rule, applied by hand because
    // these two stack outward-in beside JAM)
    const hint_end = 1 + st.keyHint().len;
    if (st.follow and st.playing and rx > hint_end + 7) {
        rx -= 6;
        c.putStr(rx, h - 1, "FOLLOW", theme.text, theme.header_bg);
        rx -|= 1;
    }
    // the chip's PRESENCE is the sign that there are two halves at all,
    // so it draws in co-play and nowhere else — 'v' cycles it and says
    // so on the status line (main.zig), which is where the four names
    // are taught
    if (st.module != null and st.swm != null) {
        const view: []const u8 = switch (st.grid) {
            .it => "IT",
            .unity => "UNITY",
            .poly => "POLY",
            .swm => "SWM",
        };
        if (rx > hint_end + view.len + 6) {
            rx -= view.len;
            c.putStr(rx, h - 1, view, theme.text_bright, theme.header_bg);
            rx -= 5;
            c.putStr(rx, h - 1, "GRID ", theme.text_dim, theme.header_bg);
            rx -|= 1;
        }
    }
    // THE STAMPS OBEY THE SAME CLEARANCE (s62). Their old floors were
    // `rx >= 40` / `rx >= 48` — a guess at "is there room", made before
    // the key hint was as long as it is, and at the 80-column floor a
    // co-play session drew them straight through it: the bar read
    // `TAB pat/iP01 ------  GRID UNITY`. A missing stamp costs a glance
    // (the instruments page header carries `I nn P nn S nn`); a key hint
    // with a number growing out of the middle of it costs trust.
    if (st.swm != null and rx > hint_end + 5) {
        // "W02" — what SWM-cell entry stamps (the bank namespace)
        var wb: [3]u8 = .{ '-', '-', '-' };
        var wcol = theme.text_dim;
        const wn = st.stampForSw();
        if (wn != 0) {
            _ = std.fmt.bufPrint(&wb, "W{X:0>2}", .{wn}) catch {};
            wcol = theme.sid_hdr;
        }
        rx -|= 4;
        c.putStr(rx, h - 1, &wb, wcol, theme.header_bg);
    }
    if (st.module != null and st.swmView() == null and rx > hint_end + 4) {
        // "P03 S01" — what note entry writes per column kind, as the
        // cell will show it (hex); a dim half has nothing to write
        var pb: [3]u8 = .{ '-', '-', '-' };
        var pcol = theme.text_dim;
        const pn = st.stampFor(.it);
        if (pn != 0) {
            _ = std.fmt.bufPrint(&pb, "{c}{X:0>2}", .{ @as(u8, if (st.module.?.flags.instruments) 'I' else 'P'), pn }) catch {};
            pcol = theme.ins_col;
        }
        var sb: [3]u8 = .{ '-', '-', '-' };
        var scol = theme.text_dim;
        const sn = st.stampFor(.sd);
        if (sn != 0) {
            _ = std.fmt.bufPrint(&sb, "S{X:0>2}", .{sn}) catch {};
            scol = theme.sid_hdr;
        }
        // ... and in a DUST or DUSK column that column's own patch, behind the
        // two, or alone where the row has no room for all three
        const kind = st.colKindOf(st.cursor_chan);
        if (kind == .syn or kind == .dusk) {
            var yb: [3]u8 = undefined;
            const text = std.fmt.bufPrint(&yb, "{c}{X:0>2}", .{ @as(u8, if (kind == .syn) 'D' else 'K'), st.stampForChan(st.cursor_chan) }) catch "";
            rx -|= 3;
            c.putStr(rx, h - 1, text, theme.accent_hot, theme.header_bg);
            rx -|= 1;
        }
        if (rx <= hint_end + 8) return;
        rx -|= 7;
        c.putStr(rx, h - 1, &pb, pcol, theme.header_bg);
        c.putStr(rx + 4, h - 1, &sb, scol, theme.header_bg);
    }
}

/// What a column's meter reads, 0..1 before the gamma: the same UI-side
/// levels THE CONSOLE draws (main.zig swap-reads and decays them on every
/// page), walked through THE COLUMN MAP like the label above it. An IT
/// channel is the player's published voice level (it follows the SOUND,
/// not the gain); a chip voice, an SW track, a DUST or a DUSK slot is its
/// envelope — the same sources the VU page's bars use (vizview.barSrc).
pub fn meterLevel(st: *const State, view_col: usize) f32 {
    if (st.colSwTrack(view_col)) |trk| {
        if (trk >= swmod.MAX_TRACKS) return 0;
        return st.mix_chip_env[@min(trk / 3, 3)][trk % 3];
    }
    const ch = st.colChan(view_col) orelse return 0;
    if (st.sidLocOf(ch)) |l| return st.mix_chip_env[@min(l.chip, 3)][@min(l.voice, 2)];
    if (st.dustSlotOf(ch)) |sl| return st.mix_syn_env[@min(sl, 3)];
    if (st.duskSlotOf(ch)) |sl| return st.mix_dusk_env[@min(sl, 7)];
    // the player stops publishing when the transport stops, so its last
    // level would stand forever (the VU page's gate, the same reason)
    if (!st.playing) return 0;
    return st.mix_ch_level[@min(ch, st.mix_ch_level.len - 1)];
}

pub const MeterFamily = enum { pcm, sid, syn, dusk };

fn meterFamily(st: *const State, view_col: usize) MeterFamily {
    if (st.colSwTrack(view_col) != null) return .sid;
    const ch = st.colChan(view_col) orelse return .sid;
    if (st.isSidChan(ch)) return .sid;
    if (st.dustSlotOf(ch) != null) return .syn;
    if (st.duskSlotOf(ch) != null) return .dusk;
    return .pcm;
}

/// How many EIGHTHS of a cell a level fills in a bar `cells` wide — the
/// console's gamma opens the low end the same way (theme.mix_gamma).
pub fn meterEighths(level: f32, cells: usize) usize {
    const lv = std.math.pow(f32, std.math.clamp(level, 0, 1), theme.mix_gamma);
    return @intFromFloat(@round(lv * @as(f32, @floatFromInt(cells * 8))));
}

/// `▏▎▍▌▋▊▉█` — index n-1 is n eighths of a cell, left-aligned.
const EIGHTHS = [8]u21{ 0x258F, 0x258E, 0x258D, 0x258C, 0x258B, 0x258A, 0x2589, 0x2588 };

/// The bar wears THE CONSOLE's own ramp (m64 picked it over a solid
/// header colour and a tinted lane, s168): each cell is its family's
/// LO->HI colour at its place along the bar, so a loud channel's tip runs
/// hot and the grid and the mixer speak one colour. The ramp starts a
/// third of the way up — LO itself is too dark to read as text ink.
fn drawMeterRow(c: *TextCanvas, st: *const State, lay: Layout) void {
    const vis = lay.total();
    const cw = st.col_view.width();
    const cells = cw - 1; // the column's gap stays a gap
    var col: usize = 0;
    while (col < vis) : (col += 1) {
        const view_col = lay.colAt(col);
        const x0 = 4 + col * cw;
        if (x0 + cells > c.w) break;
        if (lay.isSeam(col) and col > 0)
            c.put(x0 - 1, METER_ROW, '│', theme.sep, theme.bg);
        const lo: theme.V3, const hi: theme.V3 = switch (meterFamily(st, view_col)) {
            .pcm => .{ theme.STRIP_PCM_LO, theme.STRIP_PCM_HI },
            .sid => .{ theme.STRIP_SID_LO, theme.STRIP_SID_HI },
            .syn => .{ theme.STRIP_SYN_LO, theme.STRIP_SYN_HI },
            .dusk => .{ theme.STRIP_DUSK_LO, theme.STRIP_DUSK_HI },
        };
        const n = meterEighths(meterLevel(st, view_col), cells);
        var k: usize = 0;
        while (k < cells and k * 8 < n) : (k += 1) {
            const t = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(cells));
            const fg = theme.addLight(theme.bg, theme.mixV3(lo, hi, 0.35 + 0.65 * t));
            c.put(x0 + k, METER_ROW, EIGHTHS[@min(8, n - k * 8) - 1], fg, theme.bg);
        }
    }
}

/// `▁▂▃▄▅▆▇█` — index n-1 is n eighths of a cell, from the bottom.
const EIGHTHS_UP = [8]u21{ 0x2581, 0x2582, 0x2583, 0x2584, 0x2585, 0x2586, 0x2587, 0x2588 };

/// The rail: `ORD` over the order list — pattern numbers, IT's own
/// order-list look, the playing order a third of the way down so what
/// comes next always shows — and
/// under it `OUT`, the master's two channels as vertical 1/8-block bars
/// with a column between them (adjacent, L and R read as one wide bar):
/// the console's MASTER levels (the tap after the master chain), its
/// ramp, its gamma, its latched red for a clip.
fn drawRail(c: *TextCanvas, st: *const State, grid_end: usize) void {
    const rw = railWidth(st, c.w);
    if (rw == 0) return;
    const m = st.module orelse return;
    const x0 = c.w - rw;
    const xt = x0 + 1;
    const bot = c.h - FOOT_ROWS - 1; // the rail's last row
    // the slack between the grid and the rail is opaque like both
    var y: usize = ROWS_TOP;
    while (y <= bot) : (y += 1) {
        var x = grid_end;
        while (x < c.w) : (x += 1) c.put(x, y, ' ', theme.text, theme.bg);
    }
    c.putStr(xt, PATTERN_TOP, "ORD", theme.chan_hdr, theme.bg);

    // OUT: a third of the grid's height, 4..16 rows, label above
    const visible = patternHeight(c.h);
    const mh = std.math.clamp(visible / 3, 4, 16);
    const meter_top = bot + 1 - mh;
    const has_meter = meter_top >= ROWS_TOP + 6;
    if (has_meter) {
        c.putStr(xt, meter_top - 1, "OUT", theme.chan_hdr, theme.bg);
        for ([2]f32{ st.mix_master_l, st.mix_master_r }, 0..) |lv, side| {
            const n = meterEighths(lv, mh);
            var k: usize = 0;
            while (k < mh and k * 8 < n) : (k += 1) {
                const t = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(mh));
                const col = theme.mixV3(theme.MIX_MASTER_LO, theme.MIX_MASTER_HI, 0.35 + 0.65 * t);
                c.put(xt + side * 2, bot - k, EIGHTHS_UP[@min(8, n - k * 8) - 1], theme.addLight(theme.bg, col), theme.bg);
            }
            // the console's latched red (~2 s): the top cell, whatever
            // the bar has fallen to since, so a one-buffer over is seen
            if (st.mix_clip)
                c.put(xt + side * 2, meter_top, EIGHTHS_UP[7], theme.addLight(theme.bg, theme.MIX_CLIP), theme.bg);
        }
    }

    // the order list, above a blank row over the label
    const list_bot = if (has_meter) meter_top - 3 else bot;
    // THE ANCHOR (m64, s168): the playing order sits a THIRD of the way
    // down the list, always. It first rode the grid's playhead line,
    // which walks to the grid's edges at a pattern's start and end — so
    // the list slid down during every pattern and shrank to one entry
    // just before the next order, when what comes next matters most. A
    // fixed centre line held still but left two entries at 99x27.
    const here_y = ROWS_TOP + (list_bot + 1 - ROWS_TOP) / 3;
    const cur = @min(st.play_order, m.orders.len -| 1);
    var buf: [4]u8 = undefined;
    y = ROWS_TOP;
    while (y <= list_bot) : (y += 1) {
        const oi = @as(isize, @intCast(cur)) + @as(isize, @intCast(y)) - @as(isize, @intCast(here_y));
        if (oi < 0 or oi >= @as(isize, @intCast(m.orders.len))) continue;
        const o: usize = @intCast(oi);
        const pv = m.orders[o];
        const here = o == cur;
        const fg = if (here) theme.accent_hot else if (pv >= 0xFE) theme.dots else theme.text_dim;
        const ps: []const u8 = switch (pv) {
            0xFE => "+++",
            0xFF => "---",
            else => std.fmt.bufPrint(&buf, "{X:0>2}", .{pv}) catch "",
        };
        if (here) c.put(x0, y, 0x25B6, fg, theme.bg);
        c.putStr(xt, y, ps, fg, theme.bg);
    }
}

fn drawPatternRow(c: *TextCanvas, st: *const State, y: usize, row: usize, lay: Layout) void {
    const vis = lay.total();
    var buf: [4]u8 = undefined;
    // POLY maps the IT clock line to its bright lap; other views: play_row
    const on_playhead = st.playing and st.play_pattern == st.pattern_idx and
        row == itPlayheadRow(st);
    const label = std.fmt.bufPrint(&buf, "{X:0>2}", .{row}) catch "??";
    const lcol = if (row == st.cursor_row or on_playhead)
        theme.text_bright
    else if (row % st.beatRows() == 0)
        theme.rownum_beat
    else
        theme.rownum;
    // label margin joins the full-row bars (playhead > cursor row > beat)
    const lbg = pulseTint(st, null, row, if (on_playhead)
        theme.playhead_bg
    else if (row == st.cursor_row)
        theme.cursor_row_bg
    else if (row % st.beatRows() == 0)
        theme.row_beat_bg
    else
        theme.bg);
    // the margin is opaque like the grid beside it (paintCellBg, s167)
    c.putRepeat(0, y, 4, ' ', theme.text, lbg);
    c.putStr(1, y, label, lcol, lbg);

    var col: usize = 0;
    const cw = st.col_view.width();
    while (col < vis) : (col += 1) {
        const x0 = 4 + col * cw;
        drawCell(c, st, x0, y, row, lay.colAt(col), on_playhead);
        // a silenced column's ink recedes toward its paper (M17 eye
        // candy, m64): mute is visible where you write, not just on
        // the console. The cursor cell keeps its ink.
        if (st.colSilent(lay.colAt(col))) dimSpan(c, x0, y, cw - 1);
        if (lay.isSeam(col) and col > 0)
            c.put(4 + col * cw - 1, y, '│', theme.sep, theme.bg);
    }
}

/// Fade a span's glyphs toward their backgrounds (the muted-column
/// wash). A dimmed CURSOR is a lost cursor — those cells keep theirs.
fn dimSpan(c: *TextCanvas, x: usize, y: usize, n: usize) void {
    if (y >= c.h) return;
    var i: usize = 0;
    while (i < n and x + i < c.w) : (i += 1) {
        const cell = &c.cells[y * c.w + x + i];
        if (std.meta.eql(cell.bg, theme.cursor_bg) or
            std.meta.eql(cell.bg, theme.cursor_bg_blink)) continue;
        cell.fg = theme.mix(cell.fg, cell.bg, theme.mute_dim);
    }
}

/// Cursor-follow for the HORIZONTAL scroll: the cursor stores a channel,
/// the scroll counts columns, so the seam between them lives here.
pub fn clampChanScroll(st: *State, cols: usize) void {
    const lay = layout(st, cols);
    const cur = st.cursorCol();
    // Cursor inside the PINNED block: the SONG side never moves — that
    // is what makes crossing the seam free, whatever the song has
    // scrolled to. The PIN moves instead, because four chips are twelve
    // columns and the pin is capped: without this the cursor walks off
    // the end of the block and simply disappears.
    if (lay.n_pinned > 0 and cur >= lay.pin_first and
        cur < lay.pin_first + lay.pin_total)
    {
        const rel = cur - lay.pin_first;
        if (rel < st.pin_scroll) st.pin_scroll = rel;
        if (rel >= st.pin_scroll + lay.n_pinned)
            st.pin_scroll = rel + 1 - lay.n_pinned;
        if (st.pin_scroll + lay.n_pinned > lay.pin_total)
            st.pin_scroll = lay.pin_total -| lay.n_pinned;
        return;
    }
    if (lay.n_pinned == 0) st.pin_scroll = 0;
    const room = @max(@as(usize, 1), channelsThatFit(st, cols) - lay.n_pinned);
    const end = lay.scroll_end;
    if (cur < st.chan_scroll) st.chan_scroll = cur;
    if (cur >= st.chan_scroll + room) st.chan_scroll = cur + 1 - room;
    if (st.chan_scroll + room > end) st.chan_scroll = end -| room;
}

/// Background for a cell's row context: playhead > cursor-row bar >
/// the beat lift (the TUNE's grid since XII, not every 4th row). `ph_sid` greens the playhead and `bar_sid`
/// grays the cursor bar for cells on SID voices; the pure SWM grid keeps
/// the blue bar (whole grid is one SID song, nothing to contrast against)
/// but green playheads.
fn rowCtxBg(st: *const State, row: usize, ph: bool, ph_sid: bool, bar_sid: bool) Rgb {
    if (ph) return if (ph_sid) theme.playhead_sid_bg else theme.playhead_bg;
    if (row == st.cursor_row)
        return if (bar_sid) theme.cursor_row_bg_sid else theme.cursor_row_bg;
    if (row % st.beatRows() == 0) return theme.row_beat_bg;
    return theme.bg;
}

// ------------------------------------------------- POLY lap mapping
// The POLY grid runs to the longest pattern; each block wraps at its
// own length. A block's transport row therefore matches SEVERAL
// unified rows (one per lap) — the BRIGHT one is the lap nearest the
// anchor (the longest block's transport row), the rest render as dim
// echoes. Aligned co-play collapses everything onto one line again.

/// The IT block's own pattern length (rows of the shown pattern).
fn itBlockLen(st: *const State) usize {
    const m = st.module orelse return @max(st.n_rows, 1);
    if (st.pattern_idx < m.patterns.len) {
        const r = m.patterns[st.pattern_idx].rows;
        if (r > 0) return r;
    }
    return @max(st.n_rows, 1);
}

/// A SW track's column header. A 1SID module keeps SW01-SW03 — that is
/// what SID-Wizard itself calls them — but the moment a module has more
/// than one chip the flat number stops meaning anything to an ear (which
/// SID is track 5 on?), so multi-SID modules wear the rig's own
/// CHIP:VOICE face instead. Same rule, same glyphs, both halves of a
/// co-play screen.
fn swTrackLabel(st: *const State, track: usize, buf: []u8) []const u8 {
    const chips = if (st.swm) |sm| sm.chips() else 1;
    if (chips <= 1)
        return std.fmt.bufPrint(buf, "SW{d:0>2}", .{track + 1}) catch "????";
    return std.fmt.bufPrint(buf, "{d}:{d} ", .{
        track / swmod.VOICES + 1, track % swmod.VOICES + 1,
    }) catch "????";
}

/// SW track `track`'s current pattern length — its OWN, which since
/// M26 is what the column ends at rather than what the grid is tall.
/// A track with no phrase to measure falls back to the whole axis: no
/// end face, which is the honest answer to "we do not know".
pub fn swTrackLen(st: *const State, track: usize) usize {
    const sm = st.swm orelse return @max(st.n_rows, 1);
    const pidx = st.swm_ptns[@min(track, swmod.MAX_TRACKS - 1)];
    if (pidx < sm.patterns.len) {
        const r = sm.patterns[pidx].len();
        if (r > 0) return r;
    }
    return @max(st.n_rows, 1);
}

/// The unified row of `local` (a block-internal row, block length
/// `len`) on the lap nearest `anchor`, inside a `total`-row grid.
fn nearestLap(local: usize, len: usize, anchor: usize, total: usize) usize {
    if (len == 0) return local;
    var best = local;
    var bestd: usize = std.math.maxInt(usize);
    var r = local;
    while (r < @max(total, local + 1)) : (r += len) {
        const d = if (r > anchor) r - anchor else anchor - r;
        if (d < bestd) {
            bestd = d;
            best = r;
        }
    }
    return best;
}

/// POLY's view anchor: the transport row of the LONGEST block (ties go
/// to the IT block — it is the clock). The longest block never wraps,
/// so its transport row IS a unified row; follow-scroll centers here.
fn polyAnchor(st: *const State) usize {
    var best_len = itBlockLen(st);
    var anchor = st.play_row;
    for (0..st.swTracks()) |t| {
        const l = swTrackLen(st, t);
        if (l > best_len) {
            best_len = l;
            anchor = st.swm_rows[t];
        }
    }
    return anchor;
}

/// The unified row the IT playhead renders on (poly: nearest lap).
fn itPlayheadRow(st: *const State) usize {
    if (!st.polyOn()) return st.play_row;
    return nearestLap(st.play_row, itBlockLen(st), polyAnchor(st), st.n_rows);
}

/// The unified row SW track `track`'s playhead renders on.
fn swPlayheadRow(st: *const State, track: usize) usize {
    const r = st.swm_rows[@min(track, swmod.MAX_TRACKS - 1)];
    if (!st.polyOn()) return r;
    return nearestLap(r, swTrackLen(st, track), polyAnchor(st), st.n_rows);
}

/// Is this SW column SHOWING the phrase the transport is PLAYING? Only
/// then may its playhead paint a row — browsing with ^F off shows a
/// different phrase, and a playhead on it would mark rows nothing is
/// sounding (the IT play_pattern == pattern_idx rule, per track).
fn swTrackLive(st: *const State, track: usize) bool {
    const t = @min(track, swmod.MAX_TRACKS - 1);
    return st.swm_play_ptns[t] == st.swm_ptns[t];
}

/// The transport row a note flash STARTS on: SW tracks follow their OWN
/// per-track rows (unity may drift from the IT clock), everything else
/// rides the IT playhead — in POLY, mapped to the bright lap. The host
/// samples this when it lights a flash (see chan_flash_row).
pub fn liveFlashRow(st: *const State, col: usize) usize {
    if (st.swmView() != null) return st.swm_rows[@min(col, swmod.MAX_TRACKS - 1)];
    const unity_it = if (st.unityOn()) st.unityItChans() else st.used_chans;
    if (col >= unity_it) return swPlayheadRow(st, col - unity_it);
    return itPlayheadRow(st);
}

/// Where `chan`'s flash is DRAWN: the row it fired on, so it fades in
/// place instead of hopping onto the next row as the playhead moves on
/// (m64 — a flash marks its note, not the transport). Shared by the
/// pixel flashes and the text ink so the layers always agree.
fn flashRow(st: *const State, chan: usize) usize {
    if (chan < st.chan_flash_row.len and st.chan_flash_row[chan] != NO_FLASH_ROW)
        return st.chan_flash_row[chan];
    return liveFlashRow(st, chan);
}

/// Amber (SID/SW voices) vs ice (PCM) — same split as the pixel flashes.
fn flashIsSid(st: *const State, col: usize) bool {
    if (st.swmView() != null) return true;
    const unity_it = if (st.unityOn()) st.unityItChans() else st.used_chans;
    if (col >= unity_it) return true;
    return if (st.colChan(col)) |ch| st.isSidChan(ch) else false;
}

/// Text ink for a row-context background — the pulse's whole road.
/// LINE/CHAR ink a firing column's cell at its transport row as
/// the flash's actual pixel light over the bar (the block is opaque
/// there — the rasterbar crosses the playhead as a solid slab). CHAR
/// additionally paints the band's flanking rows as FULL character
/// cells right here in the context bg — empty spaces included, the
/// whole row is the rasterbar ("all coloring is just character
/// size"). `chan = null` for the row-label margin (no channel, no
/// flash). Gates mirror drawPixels' pulse block exactly, and every
/// envelope decays per frame, so the paper cools on its own.
fn pulseTint(st: *const State, chan: ?usize, row: usize, base: Rgb) Rgb {
    const mode = st.pulse;
    if (mode == .off or !st.playing or
        st.play_pattern != st.pattern_idx)
        return base;
    var out = base;
    var light = theme.V3{};
    if (mode == .char and st.pulse_beat > 0.02) {
        const ph_row = itPlayheadRow(st);
        if (row + 1 == ph_row)
            light = light.add(theme.PULSE_BEAT.scale(st.pulse_beat * theme.halo_thump_up));
        if (row == ph_row + 1)
            light = light.add(theme.PULSE_BEAT.scale(st.pulse_beat * theme.halo_thump_down));
    }
    if (chan) |ch| {
        if (ch < st.chan_flash.len) {
            const fl = st.chan_flash[ch];
            if (fl > FLASH_MIN) {
                const frow = flashRow(st, ch);
                const sid = flashIsSid(st, ch);
                if (row == frow) {
                    const fcol = if (sid) theme.PULSE_NOTE_SID else theme.PULSE_NOTE;
                    light = light.add(fcol.scale(fl * theme.halo_flash_center));
                } else if (mode == .char and frow < st.n_rows and
                    (row + 1 == frow or row == frow + 1))
                {
                    const fcol = if (sid) theme.PULSE_NOTE_SID else theme.PULSE_NOTE;
                    light = light.add(fcol.scale(fl * theme.halo_flash_side));
                }
            }
        }
    }
    if (light.r + light.g + light.b > 0.01) out = theme.addLight(out, light);
    return out;
}

/// Fill the cell block (plus its trailing gap column, which takes the row
/// context so the bars run continuous). PLAIN CELLS FILL TOO (XXVIII,
/// m64 s167, "(a) opaque"): they used to stay transparent so the motes
/// and the cursor row's glow showed through — but only the unwritten
/// seams did, so every field read as a black box with lit seams around
/// the cursor. The grid's ground is one flat colour now.
/// The cell's own bar (cursor/playhead/beat) plus the gap column, which
/// keeps the ROW context instead — that is what makes a highlighted cell
/// read as a cell and not as a run across the whole line.
fn paintCellBg(c: *TextCanvas, cw: usize, x: usize, y: usize, block: Rgb, ctx: Rgb) void {
    c.putRepeat(x, y, cw - 1, ' ', theme.focus_fg, block);
    c.put(x + cw - 1, y, ' ', theme.focus_fg, ctx);
}

/// THE END FACE (M26): what a column shows on a row its own block does
/// not have. The boundary row wears a rule carrying the LENGTH — the
/// number is the point, so it is drawn wherever it fits and the rule
/// degrades to plain dashes on the ^W narrow faces (where the header's
/// `↕NN` chip carries it instead). Everything past that is paper.
///
/// The cell background is already painted by the caller, cursor
/// included: a cursor parked past a column's end is still a cursor, and
/// a lost one is worse than a wrong one.
fn drawEndFace(
    c: *TextCanvas,
    x: usize,
    y: usize,
    cw: usize,
    face: patedit.RowFace,
    len: usize,
    bg: Rgb,
) void {
    if (face != .end_rule) return; // .past is paper and nothing else
    const total = cw -| 1; // the trailing gap belongs BETWEEN columns
    if (total == 0) return;
    var nb: [4]u8 = undefined;
    const num = std.fmt.bufPrint(&nb, "{X}", .{len}) catch "";
    // three widths, one shape: spaced when a dash can flank each side,
    // hugging (`─16─`) when only the dashes fit, and a bare rule when
    // not even the number does — at NOTE width the header has no room
    // for the chip either, so a rule with no number is still the right
    // statement: this column stops here.
    const gap: usize = if (num.len + 4 <= total) 1 else 0;
    if (num.len + 2 * gap + 2 <= total) {
        const pad = total - (num.len + 2 * gap);
        const left = pad / 2;
        var cx = x;
        c.putRepeat(cx, y, left, '─', theme.phrase_end, bg);
        cx += left;
        if (gap == 1) {
            c.put(cx, y, ' ', theme.phrase_end, bg);
            cx += 1;
        }
        c.putStr(cx, y, num, theme.phrase_end, bg);
        cx += num.len;
        if (gap == 1) {
            c.put(cx, y, ' ', theme.phrase_end, bg);
            cx += 1;
        }
        c.putRepeat(cx, y, pad - left, '─', theme.phrase_end, bg);
    } else {
        c.putRepeat(x, y, total, '─', theme.phrase_end, bg);
    }
}

/// Which of a cell's fields THE MARK covers, one bit per field (XII).
/// Asked once per drawn cell, so it stays a handful of range checks and
/// touches nothing when no block is up.
fn markMask(st: *const State, col: usize, row: usize) u8 {
    if (!st.sel.on) return 0;
    const g = st.selGrid();
    var m: u8 = 0;
    for (0..5) |f| {
        if (st.sel.contains(g, col, f, row)) m |= @as(u8, 1) << @intCast(f);
    }
    return m;
}

fn drawCell(
    c: *TextCanvas,
    st: *const State,
    x: usize,
    y: usize,
    row: usize,
    col: usize,
    on_playhead: bool,
) void {
    // `col` is the VIEW column — what the flash arrays and the SW-track
    // split are indexed by. `chan` is the pattern channel it draws, which
    // stopped being the same number when the SD block moved to its fixed
    // home. Cell reads and the SID test use chan; layout uses col.
    const chan = st.colChan(col) orelse col;
    // the narrow faces (^W) are the same faces with the trailing pieces
    // left off — one width, one field cap, every grid
    const cw = st.col_view.width();
    const fcap = st.col_view.fieldCap();
    const cur = row == st.cursor_row and
        (if (st.colChan(col)) |ch| ch == st.cursor_chan else col == st.cursor_chan);
    const bg_cur = if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink;
    // XXVIII D3: the grid KNOWS where the keys are — the whole cell
    if (cur) c.markKeys(x, y, cw -| 1); // the cell, not the gap after it

    // unity grid: columns past the IT block are the three SW tracks,
    // each highlighting its OWN transport row — while the songs run in
    // row-lockstep these merge with the IT playhead into one line, and
    // a free-tempo SWM (funktempo, track tempos) drifts honestly
    if (st.unityOn() and col >= st.unityItChans()) {
        const track = col - st.unityItChans();
        // POLY: this track's cells wrap at its own pattern length; its
        // playhead brightens the lap nearest the anchor, other laps of
        // the same transport row echo dimly, and each lap start gets
        // the lap line so the wrap boundary reads
        const tlen = swTrackLen(st, track);
        const lr = if (st.polyOn()) row % tlen else row;
        // UNITY ends every block at its own length, POLY wraps it — the
        // one line where the two grids differ (M26). A wrapped row is
        // always a cell, so the end face can only ever appear in UNITY.
        const face = if (st.polyOn()) patedit.RowFace.cell else patedit.rowFace(row, tlen);
        const sw_ph = st.playing and track < st.swTracks() and
            swTrackLive(st, track) and row == swPlayheadRow(st, track);
        // lap decorations only for blocks that meaningfully wrap (a 1-row
        // pattern would mark EVERY row as a lap start)
        const lap_echo = st.polyOn() and tlen > 1 and st.playing and !sw_ph and
            track < st.swTracks() and swTrackLive(st, track) and
            lr == st.swm_rows[track];
        const lap_line = st.polyOn() and tlen > 1 and lr == 0 and
            row != 0 and row != st.cursor_row;
        // the IT clock crossing the SW tracks: dim echo bar, so the
        // playhead runs continuous instead of breaking into glow slivers
        const base = if (!sw_ph and on_playhead)
            theme.playhead_echo_bg
        else if (lap_echo)
            theme.playhead_echo_bg
        else if (lap_line and !sw_ph)
            theme.lap_bg
        else
            rowCtxBg(st, row, sw_ph, true, true);
        const ctx = pulseTint(st, col, row, base);
        // the glyphs, the block and the gap all wear one ground: the
        // grid is opaque (paintCellBg), the pulse lives in the text
        const bg = if (cur) bg_cur else ctx;
        paintCellBg(c, cw, x, y, bg, ctx);
        if (face != .cell) {
            drawEndFace(c, x, y, cw, face, tlen, bg);
            return;
        }
        const fsel: ?patedit.Field = if (cur and st.edit_mode)
            patedit.fieldAt(.sd, st.cursor_field)
        else
            null;
        if (st.swm) |sm| drawSwmCell(c, st, sm, x, y, lr, track, bg, cur, fsel, markMask(st, col, row), st.sel.following, fcap);
        return;
    }

    if (st.swmView()) |sm| {
        // pure SWM grid: per-track playheads too (tracks may run at
        // their own tempos — SW's tracks are independent); play_row
        // mirrors track 0 here, and that reference line echoes dimly
        // across drifted tracks (same anti-sliver rule as unity)
        const sw_ph = st.playing and col < st.swTracks() and
            swTrackLive(st, col) and row == st.swm_rows[col];
        const ctx = pulseTint(st, col, row, if (!sw_ph and on_playhead)
            theme.playhead_echo_bg
        else
            rowCtxBg(st, row, sw_ph, true, false));
        const bg = if (cur) bg_cur else ctx;
        paintCellBg(c, cw, x, y, bg, ctx);
        // the axis is the longest phrase on screen; this column ends at
        // its OWN (M26) — and says so, because empty rows and rows that
        // do not exist looked identical before this line
        const face = patedit.rowFace(row, swTrackLen(st, col));
        if (face != .cell) {
            drawEndFace(c, x, y, cw, face, swTrackLen(st, col), bg);
            return;
        }
        const fsel: ?patedit.Field = if (cur and st.edit_mode)
            patedit.fieldAt(.sd, st.cursor_field)
        else
            null;
        drawSwmCell(c, st, sm, x, y, row, col, bg, cur, fsel, markMask(st, col, row), st.sel.following, fcap);
        return;
    }

    const sid = st.isSidChan(chan);
    // POLY: the IT block wraps at its own pattern length — content
    // repeats each lap (there IS only one pattern, every lap shows it),
    // the playhead brightens the nearest lap (via on_playhead), the
    // other laps of the transport row echo dimly, lap starts get the line
    const ilen = itBlockLen(st);
    const lr = if (st.polyOn()) row % ilen else row;
    const lap_echo = st.polyOn() and ilen > 1 and st.playing and !on_playhead and
        st.play_pattern == st.pattern_idx and lr == st.play_row;
    const lap_line = st.polyOn() and ilen > 1 and lr == 0 and row != 0 and
        row != st.cursor_row and !on_playhead;
    const base = if (lap_echo)
        theme.playhead_echo_bg
    else if (lap_line)
        theme.lap_bg
    else
        rowCtxBg(st, row, on_playhead, sid, sid);
    var ctx = pulseTint(st, col, row, base);
    // XXI.d THE MARKERS: a sync marker on this cell is an OVERLAY — a
    // wash over the row context, like the mark's, in its own hue
    if (st.markerAt(lr, chan) != null) ctx = theme.mix(ctx, theme.marker_bg, theme.MARKER_TINT);
    const bg = if (cur) bg_cur else ctx;
    paintCellBg(c, cw, x, y, bg, ctx);

    // UNITY's axis is the union now (M26), so the IT block can be the
    // SHORT one for the first time — an IT pattern under a longer SW
    // phrase ends visibly, by the same law its neighbours obey. On the
    // plain IT grid the axis IS the pattern, so this never fires; POLY
    // wraps instead.
    if (st.unityOn() and !st.polyOn()) {
        const iface = patedit.rowFace(row, ilen);
        if (iface != .cell) {
            drawEndFace(c, x, y, cw, iface, ilen, bg);
            return;
        }
    }

    if (st.module) |m| {
        var cell = itf.Cell{};
        if (st.pattern_idx < m.patterns.len) {
            const pat = &m.patterns[st.pattern_idx];
            if (lr < pat.rows and chan < itf.MAX_CHANNELS) cell = pat.at(lr, chan);
        }
        // the EDIT cursor is FIELD-level (pink = typing lands here,
        // the cockpit's edit color) on EVERY grid — the unity/poly IT
        // block is the same editable pattern; JAM mode keeps the
        // whole-cell ice block
        const fsel: ?patedit.Field = if (cur and st.edit_mode)
            patedit.fieldAt(if (sid) .sd else .it, st.cursor_field)
        else
            null;
        const mask = markMask(st, col, row);
        if (sid)
            drawSdFace(c, cell, x, y, bg, bg_cur, cur, fsel, mask, st.sel.following, fcap)
        else
            drawItFace(c, cell, x, y, bg, bg_cur, cur, fsel, mask, st.sel.following, fcap);
        return;
    }

    // no module: an empty pattern — a fresh song awaiting the editor
    drawPiece(c, x, y, "", 3, theme.dots, bg, cur);
    if (fcap < 2) return;
    drawPiece(c, x + 4, y, "", 2, theme.dots, bg, cur);
    if (fcap < 3) return;
    drawPiece(c, x + 7, y, "", 3, theme.dots, bg, cur);
    drawPiece(c, x + 11, y, "", 3, theme.dots, bg, cur);
}

/// SW pattern cell: NOTE(3) INS(2) FX(4) — the three SID voice tracks.
fn drawSwmCell(
    c: *TextCanvas,
    st: *const State,
    sm: *const swmod.SwModule,
    x: usize,
    y: usize,
    row: usize,
    chan: usize,
    bg: Rgb,
    cur: bool,
    fsel: ?patedit.Field,
    mask: u8,
    live: bool,
    fcap: usize,
) void {
    if (chan >= sm.tracks()) {
        drawPiece(c, x, y, "", 3, theme.dots, bg, cur);
        return;
    }
    const pidx = st.swm_ptns[chan];
    if (pidx >= sm.patterns.len) {
        drawPiece(c, x, y, "", 3, theme.dots, bg, cur);
        return;
    }
    const pat = &sm.patterns[pidx];
    const row_in: swmod.Row = if (row < pat.len()) pat.rows_data[row] else .{};
    // XXIII.d: the library spells it, this file colours it
    var sc: gridm.Scratch = .{};
    const p = gridm.spell(gridm.Cell.fromSw(row_in), &sc);
    var fb: [4]u8 = undefined;
    const note = p.note;
    const insx = p.ins;
    const fx = joinFx(&fb, p.fx, p.param);
    const ins_col = if (p.ins_legato)
        theme.accent_pink
    else if (p.ins_smallfx)
        theme.fx_col
    else
        theme.ins_col;
    // the field cursor rides SW cells like every other grid (they EDIT
    // now — the .swm editor); the fx piece splits 2+2 under the cursor
    // like the SD face
    const nbase = if (p.note_stop) theme.pink_dim else theme.note_col;
    const ln = pieceLook(isF(fsel, .note), cur, nbase, markBg(mask, 0, live, bg), bg);
    drawPiece(c, x, y, note, 3, ln.fg, ln.bg, isF(fsel, .note) or cur);
    if (fcap < 2) return; // NOTE face: the note IS the column
    const li = pieceLook(isF(fsel, .ins), cur, ins_col, markBg(mask, 1, live, bg), bg);
    drawPiece(c, x + 4, y, insx, 2, li.fg, li.bg, isF(fsel, .ins) or cur);
    if (fcap < 3) return; // NOTE+INS
    if (fsel != null or markSplits(mask, 2, 3)) {
        const lf = pieceLook(isF(fsel, .fx), cur, theme.fx_col, markBg(mask, 2, live, bg), bg);
        drawPiece(c, x + 7, y, if (fx.len >= 2) fx[0..2] else fx, 2, lf.fg, lf.bg, true);
        const lp = pieceLook(isF(fsel, .param), cur, theme.fx_col, markBg(mask, 3, live, bg), bg);
        drawPiece(c, x + 9, y, if (fx.len == 4) fx[2..4] else "", 2, lp.fg, lp.bg, true);
    } else {
        drawPiece(c, x + 7, y, fx, 4, if (cur) theme.focus_fg else theme.fx_col, markBg(mask, 2, live, bg), cur);
    }
}

/// XXIII.d: the library hands the effect over as two FIELDS (they are
/// two on the grid — the cursor sits in one or the other); the faces
/// draw them as ONE run when nothing splits them, exactly as they did
/// when they built that run themselves. An empty effect stays empty,
/// so the piece dots at its full width.
fn joinFx(buf: []u8, fx: []const u8, param: []const u8) []const u8 {
    if (fx.len == 0) return "";
    @memcpy(buf[0..fx.len], fx);
    if (param.len == 0) return buf[0..fx.len];
    @memcpy(buf[fx.len..][0..param.len], param);
    return buf[0 .. fx.len + param.len];
}

fn drawPiece(c: *TextCanvas, x: usize, y: usize, s: []const u8, width: usize, fg: Rgb, bg: Rgb, cur: bool) void {
    if (s.len > 0) {
        c.putStr(x, y, s, fg, bg);
    } else {
        // XXVIII A6 (m64: "a step dimmer"): a row with nothing under it
        // — its ground is the page's own — wears the dimmer dots, so the
        // beat rows, the cursor bar, the playhead and a mark read as the
        // grid's structure
        const ink = if (cur) fg else if (std.meta.eql(bg, theme.bg)) theme.dots_off else theme.dots;
        c.putRepeat(x, y, width, '·', ink, bg);
    }
}

// ------------------------------------------------- editor cell faces

const Look = struct { fg: Rgb, bg: Rgb };

/// Colors for one field piece: the ACTIVE field under the EDIT cursor
/// is the pink block (typing lands there — the cockpit's edit color),
/// the rest of the cursor cell keeps the ice block, plain cells keep
/// their column hues.
fn pieceLook(active: bool, cur: bool, base: Rgb, bg: Rgb, bg_cur: Rgb) Look {
    if (active) return .{ .fg = theme.bg, .bg = theme.accent_pink };
    if (cur) return .{ .fg = theme.cursor_fg, .bg = bg_cur };
    return .{ .fg = base, .bg = bg };
}

/// A field piece's background, tinted where THE MARK covers it (XII).
/// Field-granular because the block is: "just the volume column" is a
/// real block, and the glass has to say so rather than washing the
/// whole cell and hoping. The wash goes OVER the row context, so the
/// playhead and the cursor bar read straight through it.
fn markBg(mask: u8, idx: u3, live: bool, bg: Rgb) Rgb {
    if ((mask >> idx) & 1 == 0) return bg;
    return theme.mix(bg, theme.mark_bg, if (live) theme.MARK_TINT_LIVE else theme.MARK_TINT);
}

/// Does the mark cover exactly ONE of a face's two fx pieces? Then the
/// piece has to split even without the cursor on it, or the wash would
/// lie about where the block ends.
fn markSplits(mask: u8, a: u3, b: u3) bool {
    return ((mask >> a) & 1) != ((mask >> b) & 1);
}

fn isF(fsel: ?patedit.Field, f: patedit.Field) bool {
    return if (fsel) |s| s == f else false;
}

/// IT channel cell: NOTE(3) INS(2) VOL(3) FX(1+2). The fx piece splits
/// into letter + param under the cursor — they are separate fields.
fn drawItFace(
    c: *TextCanvas,
    cell: itf.Cell,
    x: usize,
    y: usize,
    bg: Rgb,
    bg_cur: Rgb,
    cur: bool,
    fsel: ?patedit.Field,
    mask: u8,
    live: bool,
    fcap: usize,
) void {
    // XXIII.d: the library spells it, this file colours it
    var sc: gridm.Scratch = .{};
    const p = gridm.spell(gridm.Cell.fromIt(cell, .it), &sc);
    var fb: [3]u8 = undefined;
    const note = p.note;
    const ins = p.ins;
    const vol = p.vol;
    const fx = joinFx(&fb, p.fx, p.param);
    // M33: one of DUET's own four sends wears the DUET colour, letter
    // and value together — the cell is not an IT effect at all
    const fx_base = if (p.fx_duet) theme.fx_duet else theme.fx_col;
    const nbase = if (p.note_stop) theme.pink_dim else theme.note_col;
    const ln = pieceLook(isF(fsel, .note), cur, nbase, markBg(mask, 0, live, bg), bg_cur);
    drawPiece(c, x, y, note, 3, ln.fg, ln.bg, isF(fsel, .note) or cur);
    if (fcap < 2) return; // ^W NOTE face
    const li = pieceLook(isF(fsel, .ins), cur, theme.ins_col, markBg(mask, 1, live, bg), bg_cur);
    drawPiece(c, x + 4, y, ins, 2, li.fg, li.bg, isF(fsel, .ins) or cur);
    if (fcap < 3) return; // ^W NOTE+INS face
    const lv = pieceLook(isF(fsel, .vol), cur, theme.vol_col, markBg(mask, 2, live, bg), bg_cur);
    drawPiece(c, x + 7, y, vol, 3, lv.fg, lv.bg, isF(fsel, .vol) or cur);
    if (isF(fsel, .fx) or isF(fsel, .param) or markSplits(mask, 3, 4)) {
        const lf = pieceLook(isF(fsel, .fx), cur, fx_base, markBg(mask, 3, live, bg), bg_cur);
        drawPiece(c, x + 11, y, if (fx.len > 0) fx[0..1] else "", 1, lf.fg, lf.bg, true);
        const lp = pieceLook(isF(fsel, .param), cur, fx_base, markBg(mask, 4, live, bg), bg_cur);
        drawPiece(c, x + 12, y, if (fx.len > 0) fx[1..3] else "", 2, lp.fg, lp.bg, true);
    } else {
        const lf = pieceLook(false, cur, fx_base, markBg(mask, 3, live, bg), bg_cur);
        drawPiece(c, x + 11, y, fx, 3, lf.fg, lf.bg, cur);
    }
}

/// SD column cell: the SID-Wizard face (m64: "display it like an
/// imported SWM") — NOTE(3) INS(2 hex) FX(2) VAL(2), decoded from the
/// SW-in-IT dialect. SW note names ride the same sw = it - 12 mapping
/// the audio path uses; ===/^^^/~~~ markers keep the IT glyphs.
fn drawSdFace(
    c: *TextCanvas,
    cell: itf.Cell,
    x: usize,
    y: usize,
    bg: Rgb,
    bg_cur: Rgb,
    cur: bool,
    fsel: ?patedit.Field,
    mask: u8,
    live: bool,
    fcap: usize,
) void {
    // XXIII.d: the library spells it, this file colours it
    var sc: gridm.Scratch = .{};
    const p = gridm.spell(gridm.Cell.fromIt(cell, .sd), &sc);
    const note = p.note;
    const ins = p.ins;
    const fxs = p.fx;
    const vals = p.param;
    const ins_base = if (p.ins_legato)
        theme.accent_pink // legato, SW's own glyph
    else if (p.ins_smallfx)
        theme.fx_col // ins small-FX
    else
        theme.ins_col;
    // M33: the same letter the IT columns show, in the same colour —
    // this cell drives the mixer, and a hex byte here would read as a
    // SW command it is not
    const fx_base = if (p.fx_duet) theme.fx_duet else theme.fx_col;
    const nbase = if (p.note_stop) theme.pink_dim else theme.note_col;
    const ln = pieceLook(isF(fsel, .note), cur, nbase, markBg(mask, 0, live, bg), bg_cur);
    drawPiece(c, x, y, note, 3, ln.fg, ln.bg, isF(fsel, .note) or cur);
    if (fcap < 2) return; // ^W NOTE face
    const li = pieceLook(isF(fsel, .ins), cur, ins_base, markBg(mask, 1, live, bg), bg_cur);
    drawPiece(c, x + 4, y, ins, 2, li.fg, li.bg, isF(fsel, .ins) or cur);
    if (fcap < 3) return; // ^W NOTE+INS face
    const lf = pieceLook(isF(fsel, .fx), cur, fx_base, markBg(mask, 2, live, bg), bg_cur);
    drawPiece(c, x + 7, y, fxs, 2, lf.fg, lf.bg, isF(fsel, .fx) or cur);
    const lp = pieceLook(isF(fsel, .param), cur, fx_base, markBg(mask, 3, live, bg), bg_cur);
    drawPiece(c, x + 9, y, vals, 2, lp.fg, lp.bg, isF(fsel, .param) or cur);
}

// ----------------------------------------------------------------- pixels

pub fn drawPixels(f: *movy.Frame, st: *const State) void {
    const fw = f.w;
    const fh = f.h;

    // background gradient — byte-identical between frames, so the dirty-row
    // encoder never re-sends it
    var y: i32 = 0;
    while (y < fh) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        f.hline(0, y, fw, theme.BG_TOP.lerp(theme.BG_BOT, ny));
    }

    // (the breathing strip under the header rule and the faint one over
    // the footer went with the rules, XXVIII A5 — with no rule to sit
    // on, each lit half a row of content: m64, s167, "should not be
    // like that". The band tint alone frames.)

    // XVIII THE SCOPE's band takes the bottom rows, and every layer
    // below this line is laid out in GRID rows — the focus glow, the
    // beat thump, the note flashes. They read the same shortened pane
    // the text pass drew into, or the light lands under the band while
    // the playhead it belongs to is above it (m64, s115).
    const cols_: usize = @intCast(fw);
    const ph_rows = st.oscPaneH(cols_, @intCast(@divTrunc(fh, 2)));
    const ph_px: i32 = @intCast(ph_rows * 2);

    // soft glow behind the focus row (cursor, or playhead when following)
    const rows: usize = ph_rows;
    const visible = patternHeight(rows);
    const first = firstVisibleRow(st, visible);
    const focus = focusRow(st);
    const cols: usize = @intCast(fw);
    const lay = layout(st, cols);
    const vis = lay.total();
    const chw = st.col_view.width(); // ^W: the glow follows the columns
    const cw: i32 = @intCast(@min(4 + vis * chw, cols));
    // LINE/CHAR while playing: even this soft line stays off — the char
    // modes promise no half-character light around the playhead at all
    const char_only = st.playing and (st.pulse == .line or st.pulse == .char);
    if (st.page() == .pattern and !char_only and
        focus >= first and focus < first + visible)
    {
        const line = ROWS_TOP + (focus - first);
        const py: i32 = @intCast(line * 2 + 1);
        f.ghline(0, py, cw, theme.CURSOR_GLOW.scale(if (st.playing) 0.14 else 0.10));
    }

    // ambient motes over the pattern area (and never under the band)
    var i: i32 = 0;
    while (i < 40) : (i += 1) {
        const mx = @mod(i * 37, fw);
        const my = 8 + @mod(i * 53, @max(ph_px - 14, 1));
        f.gpx(mx, my, theme.MOTE.scale(0.05));
    }
}

/// The undo name the popup titles itself with (main.zig fills it from
/// undo.scopeName for the scope under the cursor).
pub fn setUndoName(st: *State, s: []const u8) void {
    const n = @min(s.len, st.undo_name_buf.len);
    @memcpy(st.undo_name_buf[0..n], s[0..n]);
    st.undo_name_len = n;
}

/// WHERE an edit landed, in the UI's own vocabulary. `undo.zig` is a
/// DOCUMENT module and cannot name a sample field — those labels live
/// in the editor — so the naming lands here, where both the popup and
/// main.zig's status-line receipt can reach it.
pub fn undoWhere(addr: undo.Addr, buf: []u8) []const u8 {
    return undoWhereIn(null, addr, buf);
}

/// `undoWhere` with the record's SCOPE at hand — the `du_*` table
/// classes name MORPH/PITCH under a `.dusk` scope (XIV.b).
pub fn undoWhereIn(scope: ?undo.Scope, addr: undo.Addr, buf: []u8) []const u8 {
    if (addr == .smp_field) {
        const fi = addr.smp_field;
        if (fi < @typeInfo(smpedit.Field).@"enum".fields.len)
            return smpedit.fieldLabel(@enumFromInt(fi));
    }
    if (addr == .ii_field) {
        const fi = addr.ii_field;
        if (fi < @typeInfo(insedit.Field).@"enum".fields.len)
            return insedit.fieldLabel(@enumFromInt(fi));
    }
    if (addr == .chan_field) {
        const cf = addr.chan_field;
        const n = @typeInfo(ordedit.ChanField).@"enum".fields.len;
        if (cf.field < n)
            return std.fmt.bufPrint(buf, "CH{d:0>2} {s}", .{
                cf.chan + 1, ordedit.fieldLabel(@enumFromInt(cf.field)),
            }) catch undo.addrTextIn(scope, addr, buf);
    }
    return undo.addrTextIn(scope, addr, buf);
}

/// One history line: where, from what, to what.
fn undoLine(scope: ?undo.Scope, rec: undo.Record, buf: []u8) []const u8 {
    if (rec.addr == .smp_field) {
        var wbuf: [24]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            undoWhereIn(scope, rec.addr, &wbuf),
            undo.wordOf(rec.before),
            undo.wordOf(rec.after),
        }) catch undo.describeIn(scope, rec, buf);
    }
    if (rec.addr == .ii_field) {
        var wbuf: [24]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            undoWhereIn(scope, rec.addr, &wbuf),
            @as(i32, @bitCast(undo.wordOf(rec.before))),
            @as(i32, @bitCast(undo.wordOf(rec.after))),
        }) catch undo.describeIn(scope, rec, buf);
    }
    return undo.describeIn(scope, rec, buf);
}

/// THE UNDO HISTORY (^U): the scope's stack, newest at the top. The
/// entries above the HEAD line have been undone and are waiting for
/// ^Y — dimmed, because they are the future, not the past. main.zig
/// owns the keys; this only draws.
///
/// It is also the test surface: `--dump-screen --page undo` prints this
/// as text, so one headless assertion covers a whole key script.
pub fn drawUndoPopup(c: *TextCanvas, st: *const State) void {
    if (!st.undo_popup) return;
    const w: usize = 52;
    const rows: usize = 14; // history lines the box shows
    const h: usize = rows + 4;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    var tbuf: [40]u8 = undefined;
    const name = st.undo_name_buf[0..st.undo_name_len];
    const title = std.fmt.bufPrint(&tbuf, " UNDO - {s} ", .{name}) catch " UNDO ";
    widgets.frame(c, x0, y0, w, h, title);

    const v = st.undo_view;
    if (v.recs.len == 0) {
        c.putStr(x0 + 3, y0 + 2, "no edits recorded here yet", theme.text_dim, theme.bg);
        if (st.undo_list_len > 0) {
            c.putStr(x0 + 3, y0 + 4, "^Z takes back the last step of the list:", theme.text_dim, theme.bg);
            c.putStr(x0 + 3, y0 + 5, st.undo_list_buf[0..@min(st.undo_list_len, w - 6)], theme.text, theme.bg);
        }
    }
    // newest first: entry i of the list is record recs.len-1-i
    var line: usize = 0;
    var i: usize = st.undo_scroll;
    var head_drawn = v.recs.len == 0; // nothing to stand between
    while (line < rows and i < v.recs.len) : (i += 1) {
        const idx = v.recs.len - 1 - i;
        const done = idx < v.cursor;
        if (done and !head_drawn) {
            // the present: everything below is the past
            const y = y0 + 2 + line;
            c.putStr(x0 + 2, y, "---- HEAD ", theme.accent_hot, theme.bg);
            var j: usize = x0 + 12;
            while (j < x0 + w - 2) : (j += 1) c.putStr(j, y, "-", theme.accent, theme.bg);
            head_drawn = true;
            line += 1;
            if (line >= rows) break;
        }
        var buf: [96]u8 = undefined;
        const text = undoLine(v.scope, v.recs[idx], &buf);
        const sel = i == st.undo_sel;
        const fg = if (done) theme.text else theme.text_dim;
        var nbuf: [8]u8 = undefined;
        const num = std.fmt.bufPrint(&nbuf, "{d:0>3}", .{idx + 1}) catch "   ";
        // the selection is TEXT ('>'), not a colour — dumps must see it
        if (sel) c.putStr(x0 + 1, y0 + 2 + line, ">", theme.accent_hot, theme.bg);
        c.putStr(x0 + 2, y0 + 2 + line, num, if (sel) theme.accent_hot else theme.text_dim, theme.bg);
        // a gesture over several things says over how many, at the right
        const rec = v.recs[idx];
        var room: usize = w - 8;
        if (rec.things > 1) {
            var gbuf: [16]u8 = undefined;
            const more = std.fmt.bufPrint(&gbuf, "{d} things", .{rec.things}) catch "";
            room -= more.len + 1;
            c.putStr(x0 + w - 2 - more.len, y0 + 2 + line, more, theme.text_dim, theme.bg);
        }
        c.putStr(x0 + 6, y0 + 2 + line, text[0..@min(text.len, room)], fg, theme.bg);
        line += 1;
    }
    // everything on screen is still in the future: HEAD is below it
    if (!head_drawn and line < rows) {
        const y = y0 + 2 + line;
        c.putStr(x0 + 2, y, "---- HEAD ", theme.accent_hot, theme.bg);
        var j: usize = x0 + 12;
        while (j < x0 + w - 2) : (j += 1) c.putStr(j, y, "-", theme.accent, theme.bg);
    }
    var sbuf: [56]u8 = undefined;
    const stats = std.fmt.bufPrint(&sbuf, " {d} undo / {d} redo ", .{
        v.cursor, v.recs.len - v.cursor,
    }) catch " ";
    if (stats.len + 6 < w) // the title owns the left side of the border
        c.putStr(x0 + w - stats.len - 3, y0, stats, theme.text_dim, theme.header_bg);
    const hint = " ENTER travel  ^Z/^Y step  UP/DN  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// THE SAVE REPORT (VIII.5, M27 ruling 4): what the save just kept
/// that no orderlist plays. SID-Wizard would have DISCARDED these; we
/// write them and say so — the destructive rule as information.
/// main.zig owns the keys and the verb; this only draws.
///
/// One button, m64's call: *"we only need a CLEAR ALL button in the
/// report"* — per-pattern clearing gets its own spec later, and one
/// button is why this popup needs no cursor at all.
pub fn drawSaveReportPopup(c: *TextCanvas, st: *const State) void {
    if (!st.save_popup) return;
    const w: usize = 60;
    const rows: usize = 10; // list lines the box shows
    // the SW half earns a second cost line; the IT-only case must not
    // pay for it in blank space
    const cost_lines: usize = if (st.save_report.n_sw > 0) 2 else 1;
    const h: usize = rows + 5 + cost_lines;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    var tbuf: [56]u8 = undefined;
    const name = std.mem.trimRight(u8, st.save_name_buf[0..st.save_name_len], " ");
    const title = if (name.len > 0)
        (std.fmt.bufPrint(&tbuf, " SAVE REPORT - {s} ", .{name}) catch " SAVE REPORT ")
    else
        " SAVE REPORT ";
    widgets.frame(c, x0, y0, w, h, title);

    const r = &st.save_report;
    var buf: [96]u8 = undefined;

    // THE RECEIPT FACE: after CLEAR ALL there is nothing left to list,
    // and the only thing worth saying is what it bought.
    if (st.save_cleared > 0 and !r.any()) {
        c.putStr(x0 + 3, y0 + 2, std.fmt.bufPrint(&buf, "CLEARED {d} - the next save is {d} bytes smaller.", .{
            st.save_cleared, st.save_bytes,
        }) catch "CLEARED", theme.accent_hot, theme.bg);
        c.putStr(x0 + 3, y0 + 4, "^Z puts them all back, in one step.", theme.text_dim, theme.bg);
        const done_hint = " ENTER closes ";
        if (done_hint.len + 4 < w)
            c.putStr(x0 + w - done_hint.len - 3, y0 + h - 1, done_hint, theme.text_dim, theme.header_bg);
        return;
    }

    c.putStr(x0 + 3, y0 + 1, savereport.headline(r, &buf), theme.text_bright, theme.bg);

    var line: usize = 0;
    var i: usize = @min(st.save_scroll, r.n_listed -| 1);
    while (line < rows and i < r.n_listed) : (i += 1) {
        var lb: [64]u8 = undefined;
        const kind_col = if (r.list[i].kind == .sw) theme.accent_hot else theme.text;
        c.putStr(x0 + 3, y0 + 3 + line, savereport.lineText(r.list[i], &lb), kind_col, theme.bg);
        line += 1;
    }
    // a silent cap reads as "that was all of them" (GOTCHAS)
    if (r.n_listed < r.total() and line < rows) {
        c.putStr(x0 + 3, y0 + 3 + line, std.fmt.bufPrint(&buf, "... and {d} more", .{
            r.total() - r.n_listed,
        }) catch "...", theme.text_dim, theme.bg);
    } else if (r.n_listed > rows) {
        widgets.scrollbar(c, x0 + w - 2, y0 + 3, rows, r.n_listed, rows, st.save_scroll);
    }

    // the cost line: the bytes are the writer's own measurement, and
    // the SW half adds the number that makes the verb worth pressing —
    // SWM has no sparse table, so a high unplaced phrase drags every
    // empty one below it into the file
    const cost_y = y0 + h - 2 - cost_lines;
    c.putStr(x0 + 3, cost_y, std.fmt.bufPrint(&buf, "{d} bytes of pattern data", .{r.bytes}) catch "", theme.text, theme.bg);
    if (r.n_sw > 0 and r.swDragged() > 0)
        c.putStr(x0 + 3, cost_y + 1, std.fmt.bufPrint(&buf, "+ {d} empty phrases - clearing takes the file {d} -> {d}", .{
            r.swDragged(), r.sw_count, r.sw_count_after,
        }) catch "", theme.accent_hot, theme.bg)
    else if (r.n_sw > 0)
        c.putStr(x0 + 3, cost_y + 1, "SID-Wizard would have dropped these - DUET keeps them.", theme.text_dim, theme.bg);

    const armed = st.frame_no < st.save_confirm_until;
    const label = if (armed) "[ DEL AGAIN: CLEAR ALL ]" else "[ DEL: CLEAR ALL ]";
    const bx = x0 + w - label.len - 4;
    widgets.chip(c, bx, y0 + h - 2, label, if (armed) theme.accent_pink else theme.text_bright, theme.button_bg);

    const hint = " UP/DN scroll  DEL DEL clears all  ENTER closes ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// THE TRANSLATE REPORT (XII.7) — what the last TRANSLATE did, one
/// line per correspondence. m64's ruling: a status line cannot carry a
/// thousand cells' worth of honesty, so the headline stays a sentence
/// and the REASONS live here.
///
/// The list is in two halves separated by a rule, and the order is the
/// order they were first met — which is the order the tune uses them,
/// so the loudest effect is usually the top line. Nothing here is a
/// verb: it reads, ESC closes, and the paste it describes has already
/// happened (the save report's own discipline).
pub fn drawFxReportPopup(c: *TextCanvas, st: *const State) void {
    if (!st.fxr_popup) return;
    const r = &st.fxr_report;
    const w: usize = 70;
    const rows: usize = 12;
    var chb: [96]u8 = undefined;
    const chord_line = fxacross.chordLine(r, &chb);
    const h: usize = rows + 5 + @as(usize, if (chord_line != null) 1 else 0);
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    widgets.frame(c, x0, y0, w, h, " TRANSLATE REPORT ");

    var buf: [96]u8 = undefined;
    c.putStr(x0 + 3, y0 + 1, fxacross.headline(r, &buf), theme.text_bright, theme.bg);

    // the two halves: what crossed, then what did not. Drawing them in
    // one pass with a rule between keeps the counts in the order they
    // were met while still saying which kind of line you are reading.
    var line: usize = 0;
    var drawn: usize = 0;
    var seen_drop = false;
    var i: usize = 0;
    // ... and the crossings first, however they were met
    for ([_]bool{ true, false }) |want_ok| {
        i = 0;
        while (i < r.n and line < rows) : (i += 1) {
            const ok = r.rows[i].out == .g;
            if (ok != want_ok) continue;
            if (drawn < st.fxr_scroll) {
                drawn += 1;
                continue;
            }
            drawn += 1;
            if (!ok and !seen_drop and line > 0) {
                // ... and the rule only when there is something above
                // it: a translate that carried nothing needs no divider
                seen_drop = true;
                if (line < rows) {
                    var k: usize = 0;
                    while (k < w - 6) : (k += 1) c.putStr(x0 + 3 + k, y0 + 3 + line, "-", theme.text_dim, theme.bg);
                    line += 1;
                }
                if (line >= rows) break;
            }
            var lb: [96]u8 = undefined;
            c.putStr(
                x0 + 3,
                y0 + 3 + line,
                fxacross.rowText(r, i, &lb),
                if (ok) theme.text else theme.text_dim,
                theme.bg,
            );
            line += 1;
        }
    }
    if (r.n > rows)
        widgets.scrollbar(c, x0 + w - 2, y0 + 3, rows, r.n, rows, st.fxr_scroll);
    // a silent cap reads as "that was all of them" (GOTCHAS)
    if (r.n_over > 0 and line < rows)
        c.putStr(x0 + 3, y0 + 3 + line, std.fmt.bufPrint(&buf, "... and {d} more kinds, all counted above", .{
            r.n_over,
        }) catch "...", theme.text_dim, theme.bg);

    if (chord_line) |cl|
        c.putStr(x0 + 3, y0 + h - 2, cl, theme.accent_hot, theme.bg);

    const hint = " UP/DN scroll  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// The pattern-length popup ('l' on the pattern page): a one-field
/// modal over the grid. main.zig owns the keys; this only draws. The
/// SW face (len_sw, II.2) sizes the cursor column's PHRASE instead —
/// the column IS a pattern, so it says which one in phrase language.
pub fn drawLenPopup(c: *TextCanvas, st: *const State) void {
    if (!st.len_popup) return;
    const w: usize = 36;
    const h: usize = 5;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    const sw = st.len_sw != null and st.swm != null;
    widgets.frame(c, x0, y0, w, h, if (sw) " PHRASE LENGTH " else " PATTERN LENGTH ");
    var buf: [40]u8 = undefined;
    const cur = if (sw) blk: {
        const sm = st.swm.?;
        const trk: usize = @min(st.len_sw.?, swmod.MAX_TRACKS - 1);
        const pidx = @min(st.swm_ptns[trk], sm.patterns.len -| 1);
        var lb: [8]u8 = undefined;
        const rows = if (pidx < sm.patterns.len) sm.patterns[pidx].len() else 0;
        break :blk std.fmt.bufPrint(&buf, "{s}:{X:0>2}: {X} rows  ->", .{
            std.mem.trimRight(u8, swTrackLabel(st, trk, &lb), " "), pidx + 1, rows,
        }) catch return;
    } else std.fmt.bufPrint(&buf, "PAT {X:0>2}: {X} rows  ->", .{
        st.pattern_idx, itBlockLen(st),
    }) catch return;
    c.putStr(x0 + 3, y0 + 2, cur, theme.text, theme.bg);
    widgets.valueChip(c, x0 + 4 + cur.len, y0 + 2, 4, st.len_entry[0..st.len_entry_n], true, true);
    // the rails read in the base the field types in (s48)
    const hint = if (sw) " 1-F8  ENTER sets  ESC " else " 1-C8  ENTER sets  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// XXI.d THE MARKERS' popup (ALT+G): the cursor's cell named, the value
/// typed in decimal (a QUANTITY — s48's rule), ENTER sets (a second one
/// re-values), DEL clears, ESC leaves.
pub fn drawMarkerPopup(c: *TextCanvas, st: *const State) void {
    if (!st.marker_popup) return;
    const w: usize = 46;
    const h: usize = 6;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    widgets.frame(c, x0, y0, w, h, " SYNC MARKER ");
    var buf: [48]u8 = undefined;
    const have = st.markerAt(st.cursor_row, st.cursor_chan);
    const head = std.fmt.bufPrint(&buf, "P{X:0>2} row {X:0>2} ch {d}: {s}", .{
        st.pattern_idx,
        st.cursor_row,
        st.cursor_chan + 1,
        @as([]const u8, if (have != null) "a marker stands here" else "no marker here"),
    }) catch return;
    c.putStr(x0 + 3, y0 + 1, head, theme.text, theme.bg);
    var vb: [24]u8 = undefined;
    const lbl: []const u8 = if (have) |v|
        std.fmt.bufPrint(&vb, "value {d}  ->", .{v}) catch return
    else
        "value  ->";
    c.putStr(x0 + 3, y0 + 3, lbl, theme.text, theme.bg);
    widgets.valueChip(c, x0 + 4 + lbl.len, y0 + 3, 6, st.marker_entry[0..st.marker_entry_n], true, true);
    const hint = " 0-65535  ENTER sets  DEL clears  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// X.7 — THE SW FORMAT PICKER (s59, `NEW SWM…`). SID-Wizard's four
/// formats are four different TUNES, not four spellings of one: the
/// chip count fixes the magic, the track count, the extension and the
/// instrument cap in one go, and none of that can be changed afterwards
/// by editing. So the choice happens BEFORE the tune exists, and each
/// row does the arithmetic it commits you to — the cap especially,
/// which shrinks 36 > 29 > 26 > 22 and is the number that bites first.
///
/// `newsw_sel` is the chip count minus one: the row, the LAYOUTS index
/// and the answer, all the same small number.
pub fn drawNewSwPopup(c: *TextCanvas, st: *const State) void {
    if (!st.newsw_popup) return;
    const w: usize = 54;
    const h: usize = swmod.MAX_CHIPS + 6;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    widgets.frame(c, x0, y0, w, h, " NEW SID-WIZARD TUNE ");
    var buf: [64]u8 = undefined;
    for (0..swmod.MAX_CHIPS) |i| {
        const chips = i + 1;
        const l = swmod.layoutForChips(chips);
        const y = y0 + 2 + i;
        const on = st.newsw_sel == i;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        var eb: [4]u8 = undefined;
        for (eb[0..4], l.ext[0..4]) |*o, ch| o.* = std.ascii.toUpper(ch);
        c.putStr(x0 + 4, y, &eb, if (on) fg else theme.sid_hdr, bg);
        const s = std.fmt.bufPrint(&buf, "{d} SID{s}   {d: >2} tracks   ins cap {d}", .{
            chips,
            @as([]const u8, if (chips == 1) " " else "s"),
            l.tracks(),
            swmod.instBankCap(chips),
        }) catch "";
        c.putStr(x0 + 12, y, s, fg, bg);
    }
    c.putStr(x0 + 3, y0 + h - 3, "a fresh tune: one phrase per voice, every W## empty", theme.text_dim, theme.bg);
    const hint = " UP/DOWN  ENTER makes it  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// THE FX PICKER (IV.5): the scrollable all-effects list — code, name,
/// and the selected effect's parameter teaching on the bottom line
/// (the UI-explains-itself rule as a surface). The help window's
/// scrollbar, the popup frame idiom.
/// THE OPS PICKER (XII.3; the instrument lists since XXXIV.2). One popup,
/// and its TITLE is the design: it names the scope and its size, so "what
/// will this run on" is answered before anything is picked. Every row
/// prints the key that does the same thing — the picker's job is to make
/// itself unnecessary.
pub fn drawOpsPopup(c: *TextCanvas, st: *const State, km: *const kb_mod.Keymap) void {
    if (!st.ops_popup) return;
    const w: usize = if (st.ops.place != null)
        opspick.PLACE_W
    else if (st.ops.on == null) opspick.BLOCK_W else opspick.SLOT_W;
    const filter = st.ops.filter();
    const n = st.ops.count();
    const max_vis = c.h -| 9;
    const vis = @min(@max(n, 1), @max(max_vis, 4));
    const h = vis + 5;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;

    var tbuf: [64]u8 = undefined;
    const title = if (st.ops.place != null)
        st.ops.title()
    else if (st.ops.on == null) blockScope(st, &tbuf) else slotScope(st, &tbuf);
    widgets.frame(c, x0, y0, w, h, title);

    const scroll = @min(st.ops.scroll, n -| vis);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = scroll + i;
        const e = st.ops.nth(idx) orelse break;
        const y = y0 + 1 + i;
        const on = idx == st.ops.sel;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        c.putStr(x0 + 3, y, e.name, fg, bg);
        // ... and the key it duplicates, right-aligned: the fast road,
        // printed beside the slow one
        const lab = e.keyLabel(km);
        if (lab.len > 0 and lab.len + 6 < w)
            c.putStr(x0 + w - 3 - lab.len, y, lab, if (on) fg else theme.accent_hot, bg);
    }
    widgets.scrollbar(c, x0 + w - 2, y0 + 1, vis, n, vis, scroll);

    // the teaching line, then the filter/keys line
    const room = w - 6;
    if (st.ops.selected()) |sel|
        c.putStr(x0 + 3, y0 + h - 3, sel.desc[0..@min(sel.desc.len, room)], theme.text_dim, theme.bg)
    else
        c.putStr(x0 + 3, y0 + h - 3, "nothing matches - BACKSPACE widens it", theme.text_dim, theme.bg);
    var fbuf: [48]u8 = undefined;
    const foot = if (filter.len > 0)
        std.fmt.bufPrint(&fbuf, " /{s}  ENTER runs  ESC ", .{filter}) catch " ESC "
    else
        " ENTER runs  TYPE to filter  ESC ";
    if (foot.len + 4 < w)
        c.putStr(x0 + 3, y0 + h - 1, foot, theme.text_dim, theme.header_bg);
}

/// The grid's scope, spelled: a BLOCK if one is marked, else the side the
/// cursor stands on (which IS the whole pattern when the song has no SID
/// columns — so the word tells you which of the two you have). On a
/// SID-Wizard grid the columns are PHRASES, and calling them a pattern
/// would name a thing that file does not have.
fn blockScope(st: *const State, buf: []u8) []const u8 {
    const r = st.sel.rect(st.selGrid()) orelse return " OPS - nothing marked ";
    const all = r.chans() >= st.used_chans;
    const sw = st.swmView() != null;
    return std.fmt.bufPrint(buf, " {s} OPS - {d} ROWS x {d} CH ", .{
        if (!st.ops.marked)
            @as([]const u8, "BLOCK")
        else if (!all)
            "SIDE"
        else if (sw)
            "PHRASE"
        else
            "PATTERN",
        r.rows(),
        r.chans(),
    }) catch " OPS ";
}

/// ... and an instrument's: its number and its name, as its list shows
/// them. (The D##/K## banks sit outside `insSlotName`'s address space —
/// GOTCHAS, s115.)
fn slotScope(st: *const State, buf: []u8) []const u8 {
    const sec = st.rackSec();
    const at = st.ins_sel -| st.rackStart();
    const nm: []const u8 = switch (sec) {
        .iti => if (st.itiSel()) |i| i.name else "",
        .smp => if (st.smpSel()) |s| s.name else "",
        .pool, .bank => if (st.swiSel()) |i| (if (i.isBlank()) "" else i.nameTrim()) else "",
        .dust => if (at < st.dust_bank.len) st.dust_bank[at].nameTrim() else "",
        .dusk => if (at < st.dusk_bank.len) st.dusk_bank[at].nameTrim() else "",
    };
    const name = if (nm.len > 0) nm else "(empty)";
    // in a table the list is about that one first, so the frame says which
    if (st.ops.part) |p| return (if (p == .chord)
        std.fmt.bufPrint(buf, " {c}{X:0>2} {s} - CHORD {X:0>2} ", .{ secTag(sec)[0], at + 1, name, st.chord_ed.chord })
    else
        std.fmt.bufPrint(buf, " {c}{X:0>2} {s} - {s} TABLE ", .{ secTag(sec)[0], at + 1, name, p.word() })) catch " INSTRUMENT ";
    return std.fmt.bufPrint(buf, " {c}{X:0>2} {s} ", .{ secTag(sec)[0], at + 1, name }) catch " INSTRUMENT ";
}

/// THE CLIPBOARD'S HISTORY (XXXIV.3b) — one row an item, newest first:
/// where it was, what it holds, the song it came from, how old it is.
pub fn drawHistPopup(c: *TextCanvas, st: *const State) void {
    if (!st.hist_popup) return;
    const h = &st.hist;
    const w: usize = @min(c.w -| 4, 96);
    const ph = @max(h.n, 1) + 2;
    if (w < 60 or c.h < ph + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - ph) / 2;
    var tb: [48]u8 = undefined;
    var wb: [16]u8 = undefined;
    widgets.frame(c, x0, y0, w, ph, std.fmt.bufPrint(&tb, " {s} HISTORY - {d} OF {d} ", .{
        std.ascii.upperString(&wb, clipitem.word(h.ring)), h.n, clipfile.KEEP,
    }) catch " HISTORY ");
    const what = clipitem.whatOf(h.ring);
    const now = h.from orelse std.time.timestamp();
    const l = HistCols.of(h, w - 6, now);
    const undo_key = if (h.n_out > 0) st.key(.undo) else "";
    if (h.n == 0) {
        var nb: [64]u8 = undefined;
        c.putStr(x0 + 3, y0 + 1, if (undo_key.len > 0)
            std.fmt.bufPrint(&nb, "nothing left - {s} brings back what DEL removed", .{undo_key}) catch "nothing left"
        else
            "nothing left", theme.text_dim, theme.bg);
    }
    for (h.rows[0..h.n], 0..) |*r, i| {
        const y = y0 + 1 + i;
        const on = i == h.sel;
        const fg = if (on) theme.bg else theme.text;
        const dim = if (on) theme.bg else theme.text_dim;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        const right = x0 + w - 3;
        var x = x0 + 3;
        c.putStr(x, y, clipfile.text(&r.at), fg, bg);
        x += l.at + HistCols.GAP;
        if (l.ins > 0) { // a table: whose it is
            c.putStr(x, y, clipfile.text(&r.ins), fg, bg);
            x += l.ins + HistCols.GAP;
        }
        const size = clipfile.text(&r.size);
        const name = clipfile.text(&r.name);
        if (what != .ins) {
            c.putStr(x, y, size, fg, bg);
            x += l.size + HistCols.GAP;
            // whole notes and whole rows: "C-5 D-5", never "C-5 D"
            const some = switch (what) {
                .part => |p| tabclip.whole(p, name, l.name),
                else => name[0..if (name.len <= l.name) name.len else (l.name + 1) / 4 * 4 -| 1],
            };
            c.putStr(x, y, some, fg, bg);
        } else {
            // the name beside its number, as its list and the chip have it
            c.putStr(x, y, name[0..@min(name.len, l.name)], fg, bg);
            if (l.size > 0) c.putStr(x + l.name + HistCols.GAP, y, size, dim, bg);
        }
        const song = clipfile.text(&r.song);
        const sn = @min(song.len, l.song);
        c.putStr(right - l.age - HistCols.GAP - sn, y, song[0..sn], dim, bg);
        var ab: [24]u8 = undefined;
        const age = ago(&ab, now -| r.time);
        c.putStr(right - age.len, y, age, dim, bg);
    }
    var fb: [80]u8 = undefined;
    const foot = if (undo_key.len > 0)
        std.fmt.bufPrint(&fb, " ENTER pastes  DEL removes  {s} brings back  ESC ", .{undo_key}) catch " ESC "
    else
        " ENTER pastes  DEL removes  ESC ";
    if (foot.len + 4 < w) c.putStr(x0 + 3, y0 + ph - 1, foot, theme.text_dim, theme.header_bg);
}

/// The columns' widths, from what the rows hold. Where it was, its size and
/// its age stand whole; the song's name gives way first, then the name.
const HistCols = struct {
    at: usize = 0,
    ins: usize = 0,
    size: usize = 0,
    name: usize = 0,
    song: usize = 0,
    age: usize = 0,

    const GAP = 2;
    /// What the name keeps while the song's still has something to give:
    /// five notes, or two rows of a table.
    const NAME = 19;

    fn of(h: *const clipfile.History, inner: usize, now: i64) HistCols {
        var l = HistCols{};
        for (h.rows[0..h.n]) |*r| {
            var ab: [24]u8 = undefined;
            l.at = @max(l.at, clipfile.text(&r.at).len);
            l.ins = @max(l.ins, clipfile.text(&r.ins).len);
            l.size = @max(l.size, clipfile.text(&r.size).len);
            l.name = @max(l.name, clipfile.text(&r.name).len);
            l.song = @max(l.song, clipfile.text(&r.song).len);
            l.age = @max(l.age, ago(&ab, now -| r.time).len);
        }
        var fixed = l.at + l.size + l.ins + l.age + 3 * GAP;
        if (l.size > 0) fixed += GAP;
        if (l.ins > 0) fixed += GAP;
        const rest = inner -| fixed;
        l.song = @min(l.song, rest -| @min(l.name, NAME));
        l.name = @min(l.name, rest - l.song);
        return l;
    }
};

fn ago(buf: *[24]u8, secs: i64) []const u8 {
    const s: u64 = @intCast(@max(secs, 0)); // a clock that went back
    const day = 24 * 3600;
    return (if (s < 60)
        std.fmt.bufPrint(buf, "{d} s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d} min", .{s / 60})
    else if (s < day)
        std.fmt.bufPrint(buf, "{d} h", .{s / 3600})
    else
        std.fmt.bufPrint(buf, "{d} day{s}", .{ s / day, if (s < 2 * day) @as([]const u8, "") else "s" })) catch "";
}

/// THE SEQUENCE KIND PICKER (s72) — what the cell under the cursor on
/// the SWM song matrix may BECOME. Its title carries the scope the same
/// way the ops picker's does: on the row that ends a track it names the
/// law that narrowed the list, because a list that quietly lost five
/// rows teaches nothing.
pub fn drawSeqPopup(c: *TextCanvas, st: *const State) void {
    if (!st.seq_popup) return;
    const w: usize = 60;
    const filter = st.seq_pick.filter();
    const scope = st.seq_pick.scope;
    const n = seqpick.count(filter, scope);
    const max_vis = c.h -| 9;
    const vis = @min(@max(n, 1), @max(max_vis, 4));
    const h = vis + 5;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;

    var tbuf: [64]u8 = undefined;
    const title = if (scope == .terminal)
        " THE TRACK'S END - it may only be an END or a JUMP "
    else if (st.seq_pick.past)
        std.fmt.bufPrint(&tbuf, " ADD AT ROW {X:0>2} - THE TRACK'S OWN END ", .{st.seq_pick.row}) catch " ADD AT THE TRACK'S END "
    else
        // the row is an ADDRESS: hex, like the matrix draws it (s48)
        std.fmt.bufPrint(&tbuf, " PLACE AT ROW {X:0>2} ", .{st.seq_pick.row}) catch " PLACE HERE ";
    widgets.frame(c, x0, y0, w, h, title);

    const scroll = @min(st.seq_pick.scroll, n -| vis);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = scroll + i;
        const e = seqpick.nth(filter, scope, idx) orelse break;
        const y = y0 + 1 + i;
        const on = idx == st.seq_pick.sel;
        const fg = if (on) theme.bg else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        c.putStr(x0 + 3, y, e.name, fg, bg);
        // the key that does the same thing, right-aligned — the fast
        // road printed beside the slow one
        if (e.key.len + 6 < w)
            c.putStr(x0 + w - 3 - e.key.len, y, e.key, if (on) fg else theme.accent_hot, bg);
    }
    widgets.scrollbar(c, x0 + w - 2, y0 + 1, vis, n, vis, scroll);

    const room = w - 6;
    if (st.seq_pick.selected()) |sel|
        c.putStr(x0 + 3, y0 + h - 3, sel.desc[0..@min(sel.desc.len, room)], theme.text_dim, theme.bg)
    else
        c.putStr(x0 + 3, y0 + h - 3, "nothing matches - BACKSPACE widens it", theme.text_dim, theme.bg);
    var fbuf: [48]u8 = undefined;
    const foot = if (filter.len > 0)
        std.fmt.bufPrint(&fbuf, " /{s}  ENTER places  ESC ", .{filter}) catch " ESC "
    else
        " ENTER places  TYPE to filter  ESC ";
    if (foot.len + 4 < w)
        c.putStr(x0 + 3, y0 + h - 1, foot, theme.text_dim, theme.header_bg);
}

pub fn drawFxPopup(c: *TextCanvas, st: *const State) void {
    if (!st.fx_popup) return;
    // the IT lists teach in whole words ("SB0 marks the row, SBx jumps
    // back to it x times") — six more columns, still inside the floor
    const w = fxpick.popupW(st.fxpick.kind);
    const es = fxpick.list(st.fxpick.kind);
    const max_vis = c.h -| 8;
    const vis = @min(es.len, @max(max_vis, 4));
    const h = vis + 4;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    widgets.frame(c, x0, y0, w, h, switch (st.fxpick.kind) {
        .fx, .it_fx => " EFFECT (the FX column) ",
        .note => " NOTE-FX (the note column) ",
        .note_vib => " VIBRATO $6x - THE AMPLITUDE ",
        .ins_fx => " INS-FX (the instrument column) ",
        .it_sxx => " Sxx - THE S FAMILY ",
        .it_vol => " THE VOLUME COLUMN ",
        .duet => " DUET FX - THE SENDS (a-d) ",
        // XIII.c — DUST's two vocabularies, the lists here that
        // address a synth's own enum instead of a pattern byte
        .dust_src => " MOD SOURCE (what moves it) ",
        .dust_dst => " MOD DESTINATION (what it moves) ",
        // XIII.e — and the SYN column's own, which DO land in a cell
        .dust_fx => " THE DUST COLUMN'S EFFECTS ",
        .dust_sxx => " Sxx - DUST'S TWO ",
        // XIV.d — DUSK's twins, its own enums (two types, no overlap)
        .dusk_src => " MOD SOURCE (what moves it) ",
        .dusk_dst => " MOD DESTINATION (what it moves) ",
        // XIV.f — and the DUSK column's own, which DO land in a cell
        .dusk_fx => " THE DUSK COLUMN'S EFFECTS ",
        .dusk_sxx => " Sxx - DUSK'S TWO ",
        // s143c — THE SPECIAL-BYTE PICKER over the S## tables, and THE
        // MARK PICKER over the chord face: bytes that are not values
        .sw_wf => " WF-ARP-DETUNE: the special bytes ",
        .sw_pw => " PULSE: the special bytes ",
        .sw_flt => " FILTER: the special bytes ",
        .chord_mark => " THE END MARK: RETURN / LOOP ",
    });
    const scroll = @min(st.fxpick.scroll, es.len -| vis);
    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const idx = scroll + i;
        if (idx >= es.len) break;
        const e = es[idx];
        const y = y0 + 1 + i;
        const on = idx == st.fxpick.sel;
        // XIV.f — a DIMMED row (§8's Gxx ruling, and what does nothing in
        // this column): grey, still landable (the cell is data; the patch
        // it plays through can change)
        const dim = st.fxpick.dimmed(e) != null;
        const fg = if (on) theme.bg else if (dim) theme.text_dim else theme.text;
        const bg = if (on) theme.focus_bg else theme.bg;
        // the enum-addressed lists (DUST's two, DUSK's two) have no
        // code column at all: their `code` is an enum ordinal, which
        // is a fact about our storage and not something a reader
        // should be shown (XIII.c; XIV.d one bank over)
        if (fxpick.isEnumList(st.fxpick.kind)) {
            c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
            c.putStr(x0 + 3, y, e.name, fg, bg);
            continue;
        }
        var lbuf: [8]u8 = undefined;
        // the IT rows spell themselves (A, S3x, v); the SW rows are hex
        const code = (if (e.label.len != 0)
            std.fmt.bufPrint(&lbuf, " {s:<3}", .{e.label})
        else if (e.family)
            std.fmt.bufPrint(&lbuf, " {X:0>1}x ", .{e.code >> 4})
        else
            std.fmt.bufPrint(&lbuf, " {X:0>2} ", .{e.code})) catch " ?? ";
        c.putRepeat(x0 + 2, y, w - 4, ' ', fg, bg);
        c.putStr(x0 + 2, y, code, if (on) fg else theme.fx_col, bg);
        c.putStr(x0 + 7, y, e.name, fg, bg);
    }
    widgets.scrollbar(c, x0 + w - 2, y0 + 1, vis, es.len, vis, scroll);
    // the selected effect's parameter line — the teaching half. A
    // dimmed row teaches the DIM'S REASON instead: the line is what
    // the honesty is for.
    const sel = fxpick.selected(&st.fxpick);
    const desc = st.fxpick.dimmed(sel) orelse sel.desc;
    for (fxpick.descRows(desc, fxpick.descRoom(st.fxpick.kind)), 0..) |r, k|
        c.putStr(x0 + 3, y0 + h - 3 + k, r, theme.text_dim, theme.bg);
    // a DRILL row says so (ENTER walks in there, it does not enter a
    // byte); one level down, ESC is the way back up
    const hint = if (sel.drill != null)
        " ENTER opens it  ESC "
    else if (st.fxpick.back != null)
        " ENTER enters it  ESC back "
    else
        " ENTER enters it  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

/// GO TO PATTERN (^G) — the same popup shape as the length one, because
/// they are the same gesture (type a number at a thing).
pub fn drawGotoPopup(c: *TextCanvas, st: *const State) void {
    if (!st.goto_popup) return;
    const w: usize = 36;
    const h: usize = 5;
    if (c.w < w + 2 or c.h < h + 2) return;
    const x0 = (c.w - w) / 2;
    const y0 = (c.h - h) / 2;
    var buf: [40]u8 = undefined;
    var hbuf: [40]u8 = undefined;
    // an SW column's ^G goes to a PHRASE — the column's own name in the
    // prompt, 1-based numbers like the caption it will spin
    if (st.goto_sw) |trk| {
        const sm = st.swm orelse return;
        widgets.frame(c, x0, y0, w, h, " GO TO PHRASE ");
        var lb: [8]u8 = undefined;
        const label = std.mem.trimRight(u8, swTrackLabel(st, trk, &lb), " ");
        const cur = std.fmt.bufPrint(&buf, "{s} at {X:0>2}  ->", .{
            label, @min(st.swm_ptns[@min(trk, swmod.MAX_TRACKS - 1)], sm.patterns.len -| 1) + 1,
        }) catch return;
        c.putStr(x0 + 3, y0 + 2, cur, theme.text, theme.bg);
        widgets.valueChip(c, x0 + 4 + cur.len, y0 + 2, 4, st.goto_entry[0..st.goto_entry_n], true, true);
        const hint = std.fmt.bufPrint(&hbuf, " 1-{X}  SHIFT+arrows  ENTER  ESC ", .{
            sm.patterns.len,
        }) catch " ENTER goes  ESC ";
        if (hint.len + 4 < w)
            c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
        return;
    }
    widgets.frame(c, x0, y0, w, h, " GO TO PATTERN ");
    const cur = std.fmt.bufPrint(&buf, "at {X:0>2}  ->", .{st.pattern_idx}) catch return;
    c.putStr(x0 + 3, y0 + 2, cur, theme.text, theme.bg);
    widgets.valueChip(c, x0 + 4 + cur.len, y0 + 2, 4, st.goto_entry[0..st.goto_entry_n], true, true);
    const hint = std.fmt.bufPrint(&hbuf, " 0-{X}  SHIFT+arrows  ENTER  ESC ", .{
        st.n_patterns -| 1,
    }) catch " ENTER goes  ESC ";
    if (hint.len + 4 < w)
        c.putStr(x0 + w - hint.len - 3, y0 + h - 1, hint, theme.text_dim, theme.header_bg);
}

// ------------------------------------------------------------------ tests

// VII.3's one real piece of work: the FORWARD map. The rack has always
// had the inverse (`itiSelIdx`/`smpSelIdx`/`swiSel` turn `ins_sel` into
// a thing); this turns a cell's byte back into `ins_sel`, and the two
// have to agree at every boundary or ENTER lands on the wrong sound.
test "meterEighths: silence is empty, full is every eighth, the gamma opens the low end" {
    try std.testing.expectEqual(@as(usize, 0), meterEighths(0, 14));
    try std.testing.expectEqual(@as(usize, 14 * 8), meterEighths(1, 14));
    try std.testing.expectEqual(@as(usize, 4 * 8), meterEighths(2.5, 4)); // clamps
    // half the amplitude draws MORE than half the bar (0.5^0.6 = 0.66)
    try std.testing.expect(meterEighths(0.5, 14) > 14 * 4);
    // one eighth of a cell is reachable: the bar moves before a cell fills
    try std.testing.expectEqual(@as(usize, 1), meterEighths(std.math.pow(f32, 1.0 / 112.0, 1.0 / theme.mix_gamma), 14));
}

test "insSlotOf: three address spaces, and the SOUNDS SWITCH picks the IT one" {
    // VIII.3b: the IT halves can no longer MISS — 255 slots for a
    // one-byte number — so every I##/P## byte resolves, and only the
    // SW dialect (which types up to $3E over a bank the C64 caps at
    // 36/29/26/22) still has a byte with no address behind it.
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    // the IT tables are ADDRESS SPACES now — every slot exists
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    const blank = swinst.defaultInstrument();
    const pool = [_]swinst.SwInstrument{ blank, blank }; // S01..S02
    var bank = [_]swinst.SwInstrument{ blank, blank, blank, blank }; // W01..W04
    const sm = try swmod.createTemplate(t.allocator, 1);
    defer sm.deinit(); // it destroys itself — no second free
    // W01..W04 on the stack; the template's own bank is handed back
    // before deinit, which owns it
    const own_bank = sm.instruments;
    defer sm.instruments = own_bank;
    sm.instruments = &bank;

    var st = State{};
    st.module = &m;
    st.swm = sm;
    st.sid_pool = &pool;
    // the rack: $FF I## | $FF P## | S01 S02 | W01..W04
    const it_ins = itf.INSTRUMENTS_MAX;
    const it_all = it_ins + itf.SAMPLES_MAX;
    try t.expectEqual(it_all + 2 + 4, st.insCount());

    // byte 0 names nothing, in every space (m64: ENTER does nothing)
    for ([_]State.InsSpace{ .it, .sd, .sw }) |sp|
        try t.expectEqual(State.InsAt.empty, st.insSlotOf(sp, 0));

    // INSTRUMENT MODE: an IT byte is an I##
    m.flags.instruments = true;
    try t.expectEqual(@as(usize, 0), st.insSlotOf(.it, 1).slot);
    try t.expectEqual(@as(usize, 2), st.insSlotOf(.it, 3).slot);
    // the byte's own rail is the rack's: $FF lands, nothing misses
    try t.expectEqual(@as(usize, 0xFE), st.insSlotOf(.it, 0xFF).slot);
    // SAMPLE MODE: the SAME byte is a P##, one flip apart — which is
    // the whole reason the jump asks the switch instead of guessing
    m.flags.instruments = false;
    try t.expectEqual(it_ins, st.insSlotOf(.it, 1).slot);
    try t.expectEqual(it_ins + 1, st.insSlotOf(.it, 2).slot);
    try t.expectEqual(it_ins + 0xFE, st.insSlotOf(.it, 0xFF).slot);

    // SD: the SW window over the POOL, which starts past every IT entry
    try t.expectEqual(it_all, st.insSlotOf(.sd, 1).slot);
    try t.expectEqual(it_all + 1, st.insSlotOf(.sd, 2).slot);
    // past the pool's address space: a HARD rail, not "not loaded yet"
    try t.expectEqual(@as(u8, 'S'), st.insSlotOf(.sd, 3).over_cap.label);
    try t.expectEqual(@as(usize, 2), st.insSlotOf(.sd, 3).over_cap.cap);
    // SW: the identical-looking window over the module's own BANK
    try t.expectEqual(it_all + 2, st.insSlotOf(.sw, 1).slot);
    try t.expectEqual(it_all + 5, st.insSlotOf(.sw, 4).slot);
    try t.expectEqual(@as(u8, 'W'), st.insSlotOf(.sw, 5).over_cap.label);
    // ... so `02` is a different instrument in each of the three
    try t.expectEqual(it_ins + 1, st.insSlotOf(.it, 2).slot);
    try t.expectEqual(it_all + 1, st.insSlotOf(.sd, 2).slot);
    try t.expectEqual(it_all + 3, st.insSlotOf(.sw, 2).slot);

    // the two bytes in the ins column that are not instruments (IV.1)
    try t.expect(st.insSlotOf(.sd, 0x3F) == .not_an_instrument);
    try t.expect(st.insSlotOf(.sw, 0x3F) == .not_an_instrument);
    try t.expect(st.insSlotOf(.sd, 0x40) == .not_an_instrument);
    try t.expect(st.insSlotOf(.sw, 0xC5) == .not_an_instrument); // bit 7 too
    // ... and $3E, the dialect's last instrument byte, outruns every
    // real bank: SID-Wizard tops out at 36 addresses, the byte at 62
    try t.expect(st.insSlotOf(.sw, 0x3E) == .over_cap);

    // EVERY landing is the inverse of the rack's own question
    for (1..5) |n| {
        st.ins_sel = st.insSlotOf(.sw, @intCast(n)).slot;
        try t.expect(st.swiSel() != null);
        try t.expect(st.swiSelIsBank());
    }
    st.ins_sel = st.insSlotOf(.sd, 1).slot;
    try t.expect(st.swiSel() != null);
    try t.expect(!st.swiSelIsBank());
    m.flags.instruments = false;
    st.ins_sel = st.insSlotOf(.it, 2).slot; // sample mode: a P##
    try t.expectEqual(@as(usize, 1), st.smpSelIdx().?);
    m.flags.instruments = true;
    st.ins_sel = st.insSlotOf(.it, 2).slot;
    try t.expectEqual(@as(usize, 1), st.itiSelIdx().?);

    // an empty session has no SW address space at all, so every
    // SW-dialect byte is past its (zero-slot) end
    const bare = State{};
    try t.expectEqual(@as(usize, 0), bare.insSlotOf(.sw, 1).over_cap.cap);
    try t.expectEqual(@as(usize, 0), bare.insSlotOf(.sd, 1).over_cap.cap);
}

// XXXIV.2 — m64: *"we need no expand/shrink anymore"*. Every list shows all
// its slots, nothing under it is a stop, and END knows where the song ends.
test "every instrument list shows all its slots, and its edges" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    m.flags.instruments = true;
    var pool = [_]swinst.SwInstrument{swinst.blankInstrument()} ** 36;

    var st = State{};
    st.module = &m;
    st.sid_pool = &pool;
    st.sid_mask = 0b111;
    st.rig = sidrig.Rig.init();
    try st.rig.setDust(0, true);
    try st.rig.setDusk(0, true);
    var dust = [_]dustm.Patch{dustm.defaultPatch()} ** dustm.PATCHES;
    const dusk = [_]duskm.Patch{duskm.defaultPatch()} ** duskm.PATCHES;
    st.dust_bank = &dust;
    st.dusk_bank = &dusk;

    // the whole address space, on all of them
    for ([_]RackSec{ .iti, .smp, .pool, .dust, .dusk }, [_]usize{ 0xFF, 0xFF, 36, dustm.PATCHES, duskm.PATCHES }) |sec, n| {
        st.rack_sec = sec;
        try t.expectEqual(st.secBase(sec), st.rackStart());
        try t.expectEqual(n, st.rackEnd() - st.rackStart());
        // the last slot is the last STOP: $FF on an IT list
        try t.expectEqual(st.rackEnd() - 1, st.rackLast());
        // an empty list's END is its first slot, and a DOWN its second
        try t.expectEqual(@as(usize, 0), st.secLastUsed(sec));
        // ... and the once-a-frame sync leaves both edges alone, and pulls
        // back a cursor one past the end (there is no row down there)
        for ([_]usize{ st.rackStart(), st.rackLast() }) |edge| {
            st.ins_sel = edge;
            st.syncRackSel();
            try t.expectEqual(edge, st.ins_sel);
        }
        st.sec_sel[@intFromEnum(sec)] = 3;
        st.ins_sel = st.rackEnd();
        st.syncRackSel();
        try t.expectEqual(st.rackStart() + 3, st.ins_sel);
        st.sec_sel[@intFromEnum(sec)] = 0;
    }

    // with content, END is the last slot IN USE — holes before it or not
    const pcm = [_]i16{ 1, 2, 3, 4 };
    _ = try m.appendSampleAt(4, "e", "e.wav", 8363, 1, &pcm); // P05
    try t.expectEqual(@as(usize, 4), st.secLastUsed(.smp));
    pool[9] = swinst.defaultInstrument();
    try t.expectEqual(@as(usize, 9), st.secLastUsed(.pool));
    // a patch bank COUNTS its shaped slots (one here), so the count is
    // not the place
    dust[6].name[0] = 'X';
    try t.expectEqual(@as(usize, 1), st.secUsed(.dust));
    try t.expectEqual(@as(usize, 6), st.secLastUsed(.dust));
    // ... all the way to the last slot there is
    _ = try m.appendSampleAt(0xFE, "z", "z.wav", 8363, 1, &pcm); // P$FF
    st.rack_sec = .smp;
    try t.expectEqual(st.rackLast(), st.rackStart() + st.secLastUsed(.smp));
}

test "a newcomer lands with the top of its list on screen whenever both fit" {
    const t = std.testing;
    const sm = try swmod.createTemplate(t.allocator, 1);
    defer sm.deinit();
    var st = State{};
    st.swm = sm;
    st.rack_sec = .bank;
    const vis: usize = 20;
    // the list was left at its foot
    st.ins_sel = st.rackLast();
    st.clampRackScroll(vis);
    try t.expect(st.ins_scroll > 0);
    // W03 fits under W01
    st.landOnSlot(st.rackStart() + 2);
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 0), st.ins_scroll);
    // W1E cannot, and the list moves no further than it has to
    st.landOnSlot(st.rackStart() + 29);
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 30 - vis), st.ins_scroll);
}

// NEW FROM A SAMPLE (+I##, the VIII refinements): it maps a sample the user
// PICKS, and the picker lists the ones that hold PCM.
test "the seed picker's rows are the samples with PCM, under their own numbers" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    m.flags.instruments = true;

    var st = State{};
    st.module = &m;

    // no samples: the picker has no rows
    try t.expectEqual(@as(usize, 0), st.pcmSlotCount());
    try t.expectEqual(@as(?usize, null), st.seedSel());

    // a NAMED but empty slot is not a sample — `amber.it`'s liner notes
    // (VIII.1) would map 120 keys onto silence
    m.samples[2].name = "just a note";
    try t.expectEqual(@as(usize, 0), st.pcmSlotCount());

    // two real ones, with a hole between them: the picker's ROW index
    // and the sample NUMBER are different spaces, and `seedSel` owns
    // the translation
    const pcm = [_]i16{ 1, 2, 3, 4 };
    _ = try m.appendSampleAt(0, "a", "a.wav", 8363, 1, &pcm); // P01
    _ = try m.appendSampleAt(5, "b", "b.wav", 8363, 1, &pcm); // P06
    try t.expectEqual(@as(usize, 2), st.pcmSlotCount());
    try t.expectEqual(@as(?usize, 0), st.seedSel());
    st.seed.sel = 1;
    try t.expectEqual(@as(?usize, 5), st.seedSel()); // P06, not P02
    st.seed.sel = 99; // a stale cursor never reads past the list
    try t.expectEqual(@as(?usize, 5), st.seedSel());
}

// s53, m64's bug list. The rack's scroll and the rack's index count in
// two different spaces, and for one block they were the same number by
// accident: the list used to start at 0. `$FF` slots moved P##'s first
// row to 255 and the session's clamp — still following the GLOBAL index
// — scrolled the page clean off its own end. What the user saw was a
// SAMPLES page with no samples, no numbers and no cursor.
// s82, m64's report: "I press enter on the 01 of the SID column and I
// jump to the sample bank, not to the SID pool." The jump resolved the
// right slot — the receipt said `S01` — and then `syncRackSel` dragged
// the selection back, because the road had set `ins_sel` BY HAND while
// the rack was still showing P##. `selectSlot` is the one road that
// turns the page too; this pins the difference so no future jump can
// take the short way again.
test "rack: selectSlot turns the PAGE, and the sync leaves it alone" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    const blank = swinst.defaultInstrument();
    const pool = [_]swinst.SwInstrument{blank} ** 36;

    var st = State{};
    st.module = &m;
    st.sid_pool = &pool;
    st.sid_mask = 0b111;
    st.rack_sec = .smp; // a fresh session opens on the samples

    // BY HAND: the selection is set, the page is not, and the sync
    // walks it straight back into the section on screen
    const s01 = st.sidBase();
    st.ins_sel = s01;
    st.syncRackSel();
    try t.expect(st.ins_sel != s01);
    try t.expectEqual(RackSec.smp, st.rack_sec);

    // THROUGH selectSlot: the page follows the slot, and the sync — the
    // very thing that undid the hand-set one — leaves it exactly there
    st.selectSlot(s01);
    try t.expectEqual(RackSec.pool, st.rack_sec);
    try t.expectEqual(s01, st.ins_sel);
    st.syncRackSel();
    try t.expectEqual(s01, st.ins_sel);
    try t.expectEqual(RackSec.pool, st.rack_sec);
}

// ... and the other half of the same report: "I enter C-5 and it does
// not make a sound". The rack keeps a LAST selection per KIND, and
// before the S## section has ever been visited there is no last — so a
// duet that loaded a `.swi` on the command line stamped nothing and
// previewed nothing, forever. The fallback is the first FILLED slot.
test "rack: an SD column stamps the first filled pool slot before any pick" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    // the S## address space as a fresh session has it: every slot
    // exists and every one is BLANK (the slot law)
    var pool = [_]swinst.SwInstrument{swinst.blankInstrument()} ** 36;

    var st = State{};
    st.module = &m;
    st.sid_pool = &pool;
    st.sid_mask = 0b111;

    // an EMPTY pool has nothing to stamp, and says so elsewhere
    try t.expectEqual(@as(u8, 0), st.stampFor(.sd));
    try t.expectEqual(@as(?usize, null), st.firstFilledPool());

    // S03 holds something: it is what a typed note names
    pool[2] = swinst.defaultInstrument();
    try t.expectEqual(@as(?usize, st.sidBase() + 2), st.firstFilledPool());
    try t.expectEqual(@as(u8, 3), st.stampFor(.sd));

    // ... and a real selection always wins over the fallback
    st.last_sid_sel = st.sidBase();
    try t.expectEqual(@as(u8, 1), st.stampFor(.sd));
}

// XXXIV.5d (5a's F1): a look at the P## list used to put the SAMPLE's number
// in hand in a song whose cells name I##.
test "the number in hand is the song's own kind, and a look at the other list changes nothing" {
    const t = std.testing;
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    for ([_]usize{ 1, 2, 4 }) |i| _ = try m.appendSampleAt(i, "s", "", 8000, 1, &.{ 1, 2 });
    var st = State{};
    st.module = m;
    const n_ins = st.itInsCount();
    const look = struct {
        fn f(x: *State, at: usize) void {
            x.selectSlot(at);
            x.noteInsSelection();
        }
    }.f;

    // ---- SAMPLES: no number until one is picked
    try t.expectEqual(@as(u8, 0), st.stampFor(.it));
    look(&st, n_ins + 2);
    try t.expectEqual(@as(u8, 3), st.stampFor(.it));
    look(&st, n_ins + 0xAE); // (an empty one that somebody picked stays picked)
    try t.expectEqual(@as(u8, 0xAF), st.stampFor(.it));
    look(&st, n_ins + 2);

    // ---- THE SWITCH, no I## yet: nothing to land on but the first
    m.flags.instruments = true;
    st.landSounds(true);
    try t.expectEqual(@as(u8, 1), st.stampFor(.it));
    try t.expectEqual(n_ins + 2, st.ins_sel); // the list stays where it was
    // ... and the seed: one per sample, and P03's own is in hand
    for (0..5) |i| _ = try m.appendInstrument("i", @intCast(i + 1));
    st.landSounds(false);
    try t.expectEqual(@as(u8, 3), st.stampFor(.it));
    try t.expectEqual(@as(usize, 2), st.ins_sel); // on its slot, and not behind it
    try t.expectEqual(RackSec.iti, st.rackSec());

    // ---- INSTRUMENTS: a look at the samples, an import, a copy
    look(&st, 1);
    for ([_]usize{ 1, 4, 200 }) |p| {
        look(&st, n_ins + p);
        try t.expectEqual(@as(u8, 2), st.stampFor(.it));
        try t.expectEqual(@as(?usize, 1), st.pcmHand());
    }
    // JAM on the grid plays the one in hand, on the list the one looked at
    st.setPage(.pattern);
    try t.expectEqual(@as(usize, 1), st.jamSel());
    st.last_ins_sel = null; // ... and with none yet the first that sounds
    try t.expectEqual(@as(?usize, null), st.pcmHand());
    try t.expectEqual(@as(usize, 1), st.jamSel());
    st.setPage(.instruments);
    try t.expectEqual(n_ins + 200, st.jamSel());
    // ... and a new I## is the one in hand
    look(&st, 4);
    try t.expectEqual(@as(u8, 5), st.stampFor(.it));

    // ---- BACK: the samples' own last one, if it sounds
    look(&st, n_ins + 1);
    m.flags.instruments = false;
    st.landSounds(true);
    try t.expectEqual(@as(u8, 2), st.stampFor(.it));
    m.flags.instruments = true;
    st.landSounds(true);
    try t.expectEqual(@as(u8, 5), st.stampFor(.it)); // ... and theirs
    // an empty slot was in hand: the one that goes with the other list's
    look(&st, n_ins + 200);
    m.flags.instruments = false;
    st.landSounds(true);
    try t.expectEqual(@as(u8, 5), st.stampFor(.it)); // I05 plays P05
    // I01 plays P01, and that one is empty: silent, so not there
    look(&st, n_ins + 0);
    m.flags.instruments = true;
    st.last_ins_sel = null;
    st.landSounds(true);
    try t.expectEqual(@as(u8, 2), st.stampFor(.it));
    // the page shows a synth or SID list: it stays, the hand has landed
    st.rack_sec = .bank;
    st.last_smp_sel = null;
    m.flags.instruments = false;
    st.landSounds(true);
    try t.expectEqual(RackSec.bank, st.rack_sec);
    try t.expectEqual(@as(u8, 2), st.stampFor(.it));
}

test "XXXIV.5d: the footer says the number a note gets, in the cell's own hex" {
    const t = std.testing;
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    var c = try TextCanvas.init(t.allocator, 140, 40);
    defer c.deinit();
    var st = State{};
    st.module = m;
    st.used_chans = st.rig.colCount();
    const Say = struct { bool, usize, []const u8 };
    for ([_]Say{ .{ false, 0x1E, "P1F" }, .{ true, 0x1E, "I1F" }, .{ true, 0xFE, "IFF" }, .{ false, 2, "P03" } }) |say| {
        m.flags.instruments = say[0];
        st.last_ins_sel = say[1];
        st.last_smp_sel = st.itInsCount() + say[1];
        c.clear();
        drawText(&c, &st);
        const got = try c.dumpAlloc(t.allocator);
        defer t.allocator.free(got);
        try t.expect(std.mem.indexOf(u8, got, say[2]) != null);
    }
}

/// A duet with everything in it: samples, a filled S## pool on SID 1, DUST 1
/// and 2, DUSK 1.
pub const FullDuet = struct {
    m: itf.Module,
    pool: [36]swinst.SwInstrument,
    dust: [dustm.PATCHES]dustm.Patch,
    dusk: [duskm.PATCHES]duskm.Patch,
    km: kb_mod.Keymap,
    st: State,

    pub fn init(self: *FullDuet) !void {
        const gpa = std.testing.allocator;
        self.m = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        try self.m.initInstruments(&.{});
        try self.m.initSamples(&.{});
        self.m.flags.instruments = false;
        self.pool = @splat(swinst.blankInstrument());
        self.pool[1].data[swinst.OFF_AD] ^= 0x35; // S02 holds something, S01 not
        self.dust = @splat(dustm.defaultPatch());
        self.dusk = @splat(duskm.defaultPatch());
        self.km = kb_mod.default();
        self.st = State{ .km = &self.km };
        const st = &self.st;
        st.module = &self.m;
        st.sid_pool = &self.pool;
        st.dust_bank = &self.dust;
        st.dusk_bank = &self.dusk;
        st.rig.chips[0].model = .mos8580;
        st.rig.chips[0].chans = sidrig.homeChans(0);
        for (0..2) |i| st.rig.dust[i].on = true;
        st.rig.dust[0].patch = 1; // it plays D02
        st.rig.dusk[0].on = true;
        st.sid_mask = st.rig.sdMask();
        st.syn_mask = st.rig.dustMask();
        st.dusk_mask = st.rig.duskMask();
        st.sid_voice_chan[0] = st.rig.chips[0].chans;
        st.setPage(.pattern);
        st.selectSlot(st.secBase(.smp));
        st.noteInsSelection();
        st.last_sid_sel = null; // the S## list was not looked at yet
        st.look();
    }

    pub fn deinit(self: *FullDuet) void {
        self.m.arena.deinit();
    }

    /// The cursor goes to this slot of a list, as DOWN does.
    pub fn list(self: *FullDuet, sec: RackSec, slot: usize) void {
        const st = &self.st;
        st.setPage(.instruments);
        if (st.rackSec() != sec) st.selectSlot(st.secBase(sec));
        st.look(); // in
        st.ins_sel = st.secBase(sec) + slot;
        st.look();
    }
};

test "XXXV.3: a typed DUST or DUSK note says the patch in hand, else the slot's own" {
    const t = std.testing;
    var d: FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    const dust1 = sidrig.DUST_BASE;
    const dusk1 = sidrig.DUSK_BASE;
    try t.expectEqual(2, st.stampForChan(dust1)); // its own
    try t.expectEqual(1, st.stampForChan(dust1 + 1));
    try t.expectEqual(1, st.stampForChan(dusk1));

    d.list(.dust, 2);
    try t.expectEqual(3, st.stampForChan(dust1));
    try t.expectEqual(3, st.stampForChan(dust1 + 1)); // whichever slot is on the strip
    try t.expectEqual(1, st.rig.dust[0].patch); // the song says what it said
    try t.expectEqual(1, st.stampForChan(dusk1)); // the other synth's list was not up
    d.list(.dusk, 6);
    try t.expectEqual(7, st.stampForChan(dusk1));

    // ENTER on `05` in a cell goes there, and back on the grid it is in hand
    st.setPage(.pattern);
    st.look();
    st.selectSlot(st.secBase(.dust) + 4);
    st.setPage(.instruments);
    st.look();
    st.setPage(.pattern);
    st.look();
    try t.expectEqual(5, st.stampForChan(dust1));
    try t.expectEqual(5, st.stampForChan(dust1 + 1));
    try t.expectEqual(7, st.stampForChan(dusk1));
}

test "XXXV.3: the footer shows the column's patch, and never runs into the hint" {
    const t = std.testing;
    var d: FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    d.list(.dust, 2);
    d.list(.dusk, 11);
    st.setPage(.pattern);
    st.setKeyHint("F5 play  F7 cont  F6 pattern  F8 stop  ? help  TAB pat/ins  ^UP/DN");
    for ([_]usize{ 80, 100, 140 }) |w| for ([_]bool{ true, false }) |edit| {
        var c = try TextCanvas.init(t.allocator, w, 24);
        defer c.deinit();
        st.edit_mode = edit;
        const cases = [_]struct { usize, []const u8 }{
            .{ sidrig.DUST_BASE, "D03" }, .{ sidrig.DUSK_BASE, "K0C" }, .{ 0, "" },
        };
        for (cases) |x| {
            st.cursor_chan = x[0];
            c.clear();
            drawText(&c, st);
            const all = try c.dumpAlloc(t.allocator);
            defer t.allocator.free(all);
            const row = std.mem.trimRight(u8, all, " \n");
            const foot = row[(std.mem.lastIndexOfScalar(u8, row, '\n') orelse 0) + 1 ..];
            // the hint whole, and air behind it
            const at = std.mem.indexOf(u8, foot, st.keyHint()) orelse return error.HintCut;
            const rest = foot[at + st.keyHint().len ..];
            if (rest.len > 0) try t.expectEqual(' ', rest[0]);
            if (x[1].len > 0 and (edit or w > 80)) try t.expect(std.mem.indexOf(u8, rest, x[1]) != null);
            if (x[1].len == 0) try t.expect(std.mem.indexOfAny(u8, rest, "DK") == null);
            // all three where there is room
            if (w >= 100) try t.expect(std.mem.indexOf(u8, rest, "S02") != null);
        }
    };
}

test "XXXV.3: a typed note that cannot sound says why, one that sounds says nothing" {
    var d: FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    const m = &d.m;
    const say = struct {
        fn f(s: *const State, note: u8, ins: u8, want: ?[]const u8) !void {
            var buf: [128]u8 = undefined;
            const got = s.silentWhy(0, .{ .note = note, .ins = ins }, &buf);
            if (want) |w| try std.testing.expectEqualStrings(w, got.?) else try std.testing.expectEqual(null, got);
        }
    }.f;
    try say(st, 49, 1, "SILENT: CH01 plays samples, and P01 is empty - your S02 plays in 1:1 (ALT+RIGHT)");
    // no SID sound of one's own: the way to the list, when F4 leads there
    d.pool[1] = d.pool[0];
    st.selectSlot(st.secBase(.smp));
    try say(st, 49, 1, "SILENT: P01 is empty - F4 goes to the list, I loads a sound");
    st.selectSlot(st.secBase(.dust));
    try say(st, 49, 0x1F, "SILENT: P1F is empty - ENTER on the number goes to the slot, I loads a sound");
    st.selectSlot(st.secBase(.smp));
    // no number, a note off, a sample: nothing to say
    try say(st, 49, 0, null);
    try say(st, itf.NOTE_OFF, 1, null);
    _ = try m.appendSampleAt(0, "kick", "kick.wav", 44100, 1, &.{ 1, 2, 3 });
    try say(st, 49, 1, null);
    // the same for I##, and a key of it without a sample
    m.flags.instruments = true;
    st.selectSlot(0);
    try say(st, 49, 1, "SILENT: I01 is empty - F4 goes to the list, I loads a sound");
    _ = try m.appendInstrument("kick", 1);
    try say(st, 49, 1, null);
    m.instruments[0].note_map[48].sample = 0;
    try say(st, 49, 1, "SILENT: I01 has no sample on this key - F4 goes to the list, MAP gives it one");
    try say(st, 50, 1, null);
    m.instruments[0].note_map[48].sample = 9; // P09 is empty
    try say(st, 49, 1, "SILENT: I01 has no sample on this key - F4 goes to the list, MAP gives it one");
}

test "XXXV.3: `;` and `'` step the number the footer shows, inside its list" {
    const t = std.testing;
    var d: FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    // P01 has nothing before it, whatever list stands in front of the samples
    try t.expect(st.stepHand(-1));
    try t.expectEqual(1, st.stampForChan(0));
    try t.expect(st.stepHand(1) and st.stepHand(1));
    try t.expectEqual(3, st.stampForChan(0));
    // a SID column steps the SID instrument, and the sample stays
    st.cursor_chan = st.rig.chips[0].chans[0];
    try t.expectEqual(2, st.stampForChan(st.cursor_chan));
    try t.expect(st.stepHand(1));
    try t.expectEqual(3, st.stampForChan(st.cursor_chan));
    try t.expectEqual(3, st.stampForChan(0));
    // a DUST column its patch, from the slot's own on, and DUST2 says it as well
    st.cursor_chan = sidrig.DUST_BASE;
    try t.expect(st.stepHand(1));
    try t.expectEqual(3, st.stampForChan(st.cursor_chan));
    try t.expectEqual(3, st.stampForChan(sidrig.DUST_BASE + 1));
    for (0..40) |_| _ = st.stepHand(1);
    try t.expectEqual(dustm.PATCHES, st.stampForChan(st.cursor_chan)); // and no further
    // on a list the list: all six, first to last
    st.setPage(.instruments);
    for ([_]RackSec{ .smp, .pool, .dust, .dusk }) |sec| {
        st.selectSlot(st.secBase(sec));
        try t.expect(st.stepHand(-1));
        try t.expectEqual(st.secBase(sec), st.ins_sel);
        for (0..st.secSlots(sec) + 3) |_| _ = st.stepHand(1);
        try t.expectEqual(st.rackLast(), st.ins_sel);
        try t.expectEqual(sec, st.rackSec());
    }
}

test "XXXV.3: F4 comes back to the list and the slot one was on" {
    const t = std.testing;
    var d: FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    d.list(.pool, 1);
    st.ins_focus = .editor;
    st.setPage(.pattern);
    st.noteInsSelection();
    st.setPage(.instruments);
    st.backToRack();
    try t.expectEqual(RackSec.pool, st.rackSec());
    try t.expectEqual(st.secBase(.pool) + 1, st.ins_sel);
    try t.expectEqual(InsFocus.rack, st.ins_focus);
    // the list went with its synth: the first one there is
    d.list(.dusk, 3);
    st.rig.dusk[0].on = false;
    st.setPage(.pattern);
    st.backToRack();
    try t.expectEqual(RackSec.smp, st.rackSec());
    try t.expectEqual(st.secBase(.smp), st.ins_sel);
}

test "clampRackScroll counts in the SECTION's rows, not the rack's" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{}); // both address spaces: $FF slots each
    const blank = swinst.defaultInstrument();
    const pool = [_]swinst.SwInstrument{blank} ** 36;

    var st = State{};
    st.module = &m;
    st.sid_pool = &pool;
    st.sid_mask = 0b111; // a duet template: the S## page exists
    const vis: usize = 33; // the list rows an 40-row terminal leaves

    // THE BARE BOOT, on P##: the page opens at slot 255 and the cursor
    // is ON its first row, so nothing is scrolled at all
    st.rack_sec = .smp;
    st.ins_sel = st.secBase(.smp);
    st.ins_scroll = 12345; // whatever it was, the page owns it now
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 0), st.ins_scroll);
    // ... which is the fact the screen shows: row 0 draws P01
    try t.expectEqual(st.secBase(.smp), st.rackStart() + st.ins_scroll);
    try t.expect(st.rackStart() + st.ins_scroll < st.rackEnd());

    // walking down inside the page scrolls by the page's own rows
    st.ins_sel = st.secBase(.smp) + vis; // one past the last visible
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 1), st.ins_scroll);

    // the last slot is the foot of the page, never past it
    st.ins_sel = st.rackLast();
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 0xFF - vis), st.ins_scroll);

    // TAB into a SHORTER page arrives with the long one's offset still
    // on the dial: it is clamped to the new page, never past its end
    st.rack_sec = .pool;
    st.ins_sel = st.secBase(.pool);
    st.ins_scroll = 31;
    st.clampRackScroll(vis);
    try t.expectEqual(@as(usize, 0), st.ins_scroll);
    try t.expect(st.rackStart() + st.ins_scroll < st.rackEnd());
}

// The same key, the other half of m64's report: TAB is a LOOP, and a
// loop you can only leave from the last section has to be re-entered at
// the first. Before this, pattern -> P## -> S## -> pattern -> S## ->
// pattern, and the sample list was gone for the rest of the session.
test "TAB re-enters the rack at the end of the cycle it left from" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    try m.initInstruments(&.{});
    try m.initSamples(&.{});
    const blank = swinst.defaultInstrument();
    const pool = [_]swinst.SwInstrument{blank} ** 36;

    var st = State{};
    st.module = &m;
    st.sid_pool = &pool;
    st.sid_mask = 0b111;
    m.flags.instruments = false; // a sample-mode song: the I## are PARKED

    // THE SOUNDS SWITCH vetoes .iti, so the cycle's first stop is P##
    try t.expect(!st.secShowable(.iti));
    try t.expect(st.secShowable(.smp));
    try t.expect(st.secShowable(.pool));
    try t.expect(!st.secShowable(.bank)); // no .swm in this session

    // walked off the end at S##, as the cycle always leaves
    st.rack_sec = .pool;
    st.enterRack(true);
    try t.expectEqual(RackSec.smp, st.rackSec()); // ... and comes back at P##
    try t.expectEqual(st.secBase(.smp), st.ins_sel);
    try t.expectEqual(@as(usize, 0), st.ins_scroll);

    // SHIFT+TAB reaches the LAST section in one press, which is what
    // makes the loop reversible
    st.enterRack(false);
    try t.expectEqual(RackSec.pool, st.rackSec());
    try t.expectEqual(st.secBase(.pool), st.ins_sel);

    // and the entry remembers where each page was left (only the CYCLE
    // restarts; the cursor inside a section does not)
    st.sec_sel[@intFromEnum(RackSec.smp)] = 5;
    st.enterRack(true);
    try t.expectEqual(st.secBase(.smp) + 5, st.ins_sel);

    // INSTRUMENT MODE un-parks I##, and then it is the cycle's first stop
    m.flags.instruments = true;
    st.enterRack(true);
    try t.expectEqual(RackSec.iti, st.rackSec());
    try t.expectEqual(@as(usize, 0), st.ins_sel);
}

test "XII.4: the SW field mask counts the module's TRACKS, not three" {
    const t = std.testing;
    // A `.swm` is three tracks and a `.sws` six — the mask said `0b111`
    // for every SID-Wizard grid, so on any module past one chip the
    // tracks from the fourth up wore the IT column's FIVE-field face:
    // the cursor stopped on a volume field the dialect has no stop for,
    // and THE MARK's seam split one grid into two "sides" at track 4.
    inline for ([_]usize{ 1, 2, 4 }) |chips| {
        const sm = try swmod.createTemplate(t.allocator, chips);
        defer sm.deinit();
        var st = State{};
        st.swm = sm;
        st.used_chans = sm.tracks();
        const want: u64 = (@as(u64, 1) << @intCast(sm.tracks())) - 1;
        try t.expectEqual(want, st.colFieldMask());
        try t.expectEqual(want, st.fieldMask());
        // ... so every column is one of the SD dialect's 4-field ones,
        // and the mark's run covers the whole side
        const g = st.selGrid();
        for (0..sm.tracks()) |c| try t.expectEqual(@as(usize, 4), g.fieldCount(c));
        const run = patsel.runBounds(g, 0);
        try t.expectEqual(@as(usize, 0), run.lo);
        try t.expectEqual(sm.tracks() - 1, run.hi);
    }
}

test "s118: the SWM grid dims by VOICE — sid_mute, the chip strip, and the three solo words" {
    const t = std.testing;
    // a 2SID module: six tracks, chips 0 and 1 — the shape where "the
    // other chip" exists, so a solo's reach across chips is visible
    const sm = try swmod.createTemplate(t.allocator, 2);
    defer sm.deinit();
    var st = State{};
    st.swm = sm;
    st.used_chans = sm.tracks();
    // every column of the pure SWM grid is an SW track, none a channel
    for (0..6) |c| {
        try t.expectEqual(@as(?usize, c), st.colSwTrack(c));
        try t.expectEqual(@as(?usize, null), st.colChan(c));
        try t.expect(!st.colSilent(c));
    }
    // THE MUTE is the per-voice word (bit chip*3+voice = the track):
    // track 4 (2:2) dims alone
    st.mix_sid_mute = @as(u16, 1) << 4;
    for (0..6) |c| try t.expectEqual(c == 4, st.colSilent(c));
    st.mix_sid_mute = 0;
    // a chip STRIP mute dims its three and no other
    st.mix_strip_mute[1 + 1] = true;
    for (0..6) |c| try t.expectEqual(c >= 3, st.colSilent(c));
    st.mix_strip_mute[1 + 1] = false;
    // THE SOLO by voice: track 1 soloed keeps ONLY track 1 lit — its
    // chip-mates and the other chip both go dark
    st.mix_solo_voices = @as(u16, 1) << 1;
    try t.expect(st.soloAny());
    for (0..6) |c| try t.expectEqual(c != 1, st.colSilent(c));
    // ... and a voice solo on the other chip joins the set, one count
    st.mix_solo_voices |= @as(u16, 1) << 5;
    for (0..6) |c| try t.expectEqual(c != 1 and c != 5, st.colSilent(c));
    st.mix_solo_voices = 0;
    try t.expect(!st.soloAny());
    // a chip STRIP solo keeps its three lit (the console's own verb)
    st.mix_solo_strips = @as(u32, 1) << (1 + 0);
    for (0..6) |c| try t.expectEqual(c >= 3, st.colSilent(c));
    // a channel solo elsewhere (solo_chans, an IT channel's) still
    // silences every SW track: no track is a channel, so none is named
    st.mix_solo_strips = 0;
    st.mix_solo_chans = 1;
    for (0..6) |c| try t.expect(st.colSilent(c));
    // the CONSOLE's dots: voice 2:3 soloed by its own bit
    st.mix_solo_chans = 0;
    st.mix_solo_voices = @as(u16, 1) << 5;
    try t.expect(st.voiceSoloed(1, 2));
    try t.expect(!st.voiceSoloed(1, 1));
    try t.expect(!st.voiceSoloed(0, 2));
    try t.expect(!st.voiceSoloed(4, 0)); // no fifth chip
}

test "s118: a BOUND SD voice answers the voice word too — chanSilent and the console's dots" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    var st = State{};
    st.module = &m;
    st.rig = sidrig.Rig.init(); // chip 0's home: channels 52..54
    try st.rig.setModel(0, .mos8580);
    st.sid_mask = st.rig.sdMask();
    st.used_chans = st.rig.colCount();
    // a voice solo elsewhere silences the bound SD channels (the
    // solo set is ONE set across the three words)...
    st.mix_solo_voices = @as(u16, 1) << 4; // 2:2, nobody's column here
    try t.expect(st.chanSilent(52));
    try t.expect(st.chanSilent(0)); // ... and the PCM channels
    // ... and a bound voice survives by its own bit, exactly as by
    // its channel's — publishMixMasks' three doors
    st.mix_solo_voices = @as(u16, 1) << 1; // 1:2 = channel 53
    try t.expect(st.chanSilent(52));
    try t.expect(!st.chanSilent(53));
    try t.expect(st.chanSilent(54));
    try t.expect(st.voiceSoloed(0, 1));
    st.mix_solo_voices = 0;
    st.mix_solo_chans = @as(u64, 1) << 53; // the SD column's own solo
    try t.expect(!st.chanSilent(53));
    try t.expect(st.chanSilent(52));
    // the console's dots read the bound channel's solo through the rig
    try t.expect(st.voiceSoloed(0, 1));
    try t.expect(!st.voiceSoloed(0, 0));
}

test "s118c: THE SCOPE mid-song rule — the cursor's COLUMN shows itself, whatever the rack holds" {
    const t = std.testing;
    // This pins the decision that regressed TWICE (s118b): a duet's SD
    // column scoping to its CHIP while the song runs, independent of
    // the rack's selection. It lives here, in `zig build test`, because
    // it lived in main.zig behind a keypress before and every fix was
    // verified by a one-off GUI shot that never re-ran.
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();

    // --- a DUET: 4 IT channels + chip 0's three SD voices at 52..54 ---
    var st = State{};
    st.module = &m;
    st.rig = sidrig.Rig.init(); // it_channels = 4, chip 0 home 52..54
    try st.rig.setModel(0, .mos8580);
    st.sid_mask = st.rig.sdMask();
    st.sid_voice_chan[0] = st.rig.chips[0].chans; // sidLocOf reads THIS
    st.used_chans = st.rig.colCount();
    // State{} defaults to the pattern rung; the rule needs the song RUNNING
    try t.expect(st.page() == .pattern);

    // STOPPED: no rule — the caller shows the jam/keyboard instead
    st.playing = false;
    st.cursor_chan = 52; // chip 0 voice 0
    try t.expectEqual(@as(?OscSrc, null), st.gridScopeSource());

    // PLAYING, on the SD column: its CHIP (never the voice — the SID
    // filter runs on the sum, the source law's one wall)
    st.playing = true;
    {
        const gs = st.gridScopeSource() orelse return error.NoSource;
        try t.expectEqual(OscSrc.Kind.sid_chip, gs.kind);
        try t.expectEqual(@as(u8, 0), gs.idx); // chip 0
        try t.expectEqualStrings("chip 1", gs.where());
    }
    // the THIRD voice (54) is the same chip — the probe is the chip
    st.cursor_chan = 54;
    try t.expectEqual(@as(u8, 0), (st.gridScopeSource() orelse return error.NoSource).idx);

    // an IT column: its own CHANNEL
    st.cursor_chan = 0;
    {
        const gs = st.gridScopeSource() orelse return error.NoSource;
        try t.expectEqual(OscSrc.Kind.it_chan, gs.kind);
        try t.expectEqual(@as(u8, 0), gs.idx);
        try t.expectEqualStrings("CHANNEL 01", gs.name());
    }

    // off the pattern page: no rule (the scope is on the ins page too,
    // but the mid-song column rule is the GRID's)
    st.setPage(.instruments);
    try t.expectEqual(@as(?OscSrc, null), st.gridScopeSource());
    st.setPage(.pattern);

    // --- a pure SWM: every column is an SW track, addressed by chip ---
    const sm = try swmod.createTemplate(t.allocator, 2); // a .sws: 6 tracks
    defer sm.deinit();
    var sw = State{};
    sw.swm = sm;
    sw.used_chans = sm.tracks();
    sw.playing = true;
    // track 0 → chip 0
    sw.cursor_chan = 0;
    {
        const gs = sw.gridScopeSource() orelse return error.NoSource;
        try t.expectEqual(OscSrc.Kind.sid_chip, gs.kind);
        try t.expectEqual(@as(u8, 0), gs.idx);
    }
    // track 4 → chip 1 (trk/VOICES) — the SECOND SID, which the jam's
    // fixed chip 0 could never show: the whole reason SW tracks joined
    sw.cursor_chan = 4;
    try t.expectEqual(@as(u8, 1), (sw.gridScopeSource() orelse return error.NoSource).idx);

    // --- a DUST column defers to the jam target (slot selector), so the
    // grid rule returns null and the caller resolves it there ---
    var du = State{};
    du.module = &m;
    du.rig = sidrig.Rig.init();
    try du.rig.setDust(0, true); // slot 0 at channel 48
    du.syn_mask = du.rig.dustMask();
    du.used_chans = du.rig.colCount();
    du.playing = true;
    du.cursor_chan = sidrig.DUST_BASE; // the DUST column
    try t.expect(du.isDustChan(du.cursor_chan));
    try t.expectEqual(@as(?OscSrc, null), du.gridScopeSource());
}

// XVIII THE SCOPE lives on the two WORK pages and nowhere else (s119b,
// m64: *"when we go via CTRL+UP/DOWN to the song arrange page or mixer
// page … it is stealing screen space there"*). The band's rows are the
// ONE number every height reader takes, so this is the whole of it: on
// its pages the open band has rows, off them it has none — and it is
// still OPEN, so the way back finds it where it was left.
test "s119b: the scope's band has rows on its own pages only, and stays open across the trip" {
    const t = std.testing;
    const st = try t.allocator.create(State);
    defer t.allocator.destroy(st);
    st.* = .{};
    try t.expect(st.page() == .pattern);
    try t.expect(st.oscLivesHere());
    // closed: no rows anywhere
    try t.expectEqual(@as(usize, 0), st.oscBandRows(120, 40));
    st.osc_open = true;
    // the two work pages: the tall band at the dump size
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(120, 40));
    try t.expectEqual(40 - OSC_BAND_TALL, st.oscPaneH(120, 40));
    st.setPage(.instruments);
    try t.expect(st.oscLivesHere());
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(120, 40));
    // everywhere the screen list can take you: full height, band open
    for ([_]Page{ .song, .mixer, .mixer_fx, .project, .visualizer, .song_swm }) |p| {
        st.setPage(p);
        try t.expect(!st.oscLivesHere());
        try t.expectEqual(@as(usize, 0), st.oscBandRows(120, 40));
        try t.expectEqual(@as(usize, 40), st.oscPaneH(120, 40));
        try t.expect(st.osc_open); // parked, not closed
    }
    // ... and back: the band is where it was
    st.setPage(.pattern);
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(120, 40));
}

// XVIII.i THE LARGE BAND (s141): ALT+O's second press. The face keeps
// the rows it uses and the band takes the rest — half the screen where
// the face fills its pane, more over an S## whose tables end early.
test "s141: THE LARGE BAND takes the rows the face does not use, half the screen where it fills its pane" {
    const t = std.testing;
    const st = try t.allocator.create(State);
    defer t.allocator.destroy(st);
    st.* = .{};
    st.osc_open = true;
    st.osc_large = true;
    // the grid fills its pane: half the screen (m64's 186x53 window: 26)
    try t.expectEqual(@as(usize, 26), st.oscBandRows(186, 53));
    try t.expectEqual(@as(usize, 20), st.oscBandRows(120, 40));
    // a short window has no half to give: the ladder's own answer —
    // the tall band from 24 rows since XXVIII A5 gave every page two
    // rows, the short one two rows under that
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(80, 24));
    try t.expectEqual(OSC_BAND_SHORT, st.oscBandRows(80, 22));
    // the instruments page over an S##: SW's default instrument has
    // ONE WF row, six more make seven, drawn as eight with the append
    // slot — the face needs 10 + 8 + 5 = 23 rows (XXXI: the bottom row
    // and its blank line are two of them), the band takes 30
    var inst = swinst.blankInstrument();
    for (0..6) |r| inst = try swiedit.insertRow(&inst, .wf, r);
    try t.expectEqual(@as(usize, 7), swiedit.rowCount(&inst, .wf));
    const pool = [_]swinst.SwInstrument{inst};
    st.sid_pool = &pool;
    st.setPage(.instruments);
    st.ins_sel = st.sidBase();
    try t.expect(st.swiSel() != null);
    try t.expectEqual(@as(usize, 30), st.oscBandRows(186, 53));
    try t.expectEqual(@as(usize, 23), st.oscPaneH(186, 53));
    // one more row in the table: the face grows, the band yields it
    inst = try swiedit.insertRow(&inst, .wf, 7);
    const pool2 = [_]swinst.SwInstrument{inst};
    st.sid_pool = &pool2;
    try t.expectEqual(@as(usize, 29), st.oscBandRows(186, 53));
    // ... and never under the pane's floor: a 31-row table leaves the
    // normal band, not a sliver (the face scrolls, as it always did)
    var long = inst;
    for (8..31) |r| long = try swiedit.insertRow(&long, .wf, r);
    try t.expectEqual(@as(usize, 31), swiedit.rowCount(&long, .wf));
    const pool3 = [_]swinst.SwInstrument{long};
    st.sid_pool = &pool3;
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(186, 53));
    // the normal band is untouched by the flag's neighbour
    st.sid_pool = &pool;
    st.osc_large = false;
    try t.expectEqual(OSC_BAND_TALL, st.oscBandRows(186, 53));
    // parked off its pages: no rows, whatever the size
    st.osc_large = true;
    st.setPage(.mixer);
    try t.expectEqual(@as(usize, 0), st.oscBandRows(186, 53));
}

test "XII.5: selGrid re-plots the rig's masks into COLUMN space" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();

    var st = State{};
    st.module = &m;
    st.rig = sidrig.Rig.init(); // it_channels = 4
    try st.rig.setModel(0, .mos8580);
    try st.rig.setDusk(0, true);
    try st.rig.setDusk(5, true); // a GAP in the slots: the view still packs
    try st.rig.setDust(2, true);
    // exactly what syncRigToState publishes every frame
    st.sid_mask = st.rig.sdMask();
    st.syn_mask = st.rig.dustMask();
    st.dusk_mask = st.rig.duskMask();
    st.used_chans = st.rig.colCount(); // 4 IT + 2 DUSK + 1 DUST + 3 SD

    // channel space says 40/45 (DUSK), 50 (DUST), 52..54 (SD); the VIEW
    // packs them at columns 4-5, 6 and 7-9 — and the mark measures
    // COLUMNS, which is the whole reason selGrid re-plots. Handing the
    // channel masks through unmapped would wall nothing before col 40.
    const g = st.selGrid();
    try t.expectEqual(@as(u64, 0b0000110000), g.dusk_mask);
    try t.expectEqual(@as(u64, 0b0001000000), g.syn_mask);
    try t.expectEqual(@as(u64, 0b1110000000), g.sd_mask);

    // ... so the walls stand: four runs, one per dialect
    inline for (.{
        .{ 0, 0, 3 }, // the IT block
        .{ 4, 4, 5 }, // both DUSK columns, the slot gap closed
        .{ 6, 6, 6 }, // the one DUST slot is a run of one
        .{ 8, 7, 9 }, // the chip's three SD voices
    }) |want| {
        const run = patsel.runBounds(g, want[0]);
        try t.expectEqual(@as(usize, want[1]), run.lo);
        try t.expectEqual(@as(usize, want[2]), run.hi);
    }
}

test "s102: jamSelPlayable covers BOTH synth sections, and nothing past them" {
    const t = std.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();

    var st = State{};
    st.module = &m; // zero instruments/samples: insCount() == 0
    st.rig = sidrig.Rig.init();

    // nothing armed, nothing loaded: the rack plays nothing (every key
    // falls to the keymap)
    st.ins_sel = 0;
    try t.expect(!st.jamSelPlayable());

    // arm one of each synth — their sections start AT insCount() (the
    // empty IT side puts D01 at global index 0, which is exactly why
    // the raw `< insCount()` guard can never stand in for this)
    try st.rig.setDust(0, true);
    try st.rig.setDusk(2, true);

    // a D## and a K## both live ABOVE insCount() and are playable —
    // the K## half is the s102 fix (XIII.b patched only the D## case,
    // which kept every DUSK rack row from reaching the piano)
    st.ins_sel = st.secBase(.dust);
    try t.expect(st.dustSelIdx() != null and st.jamSelPlayable());
    st.ins_sel = st.secBase(.dusk) + 3;
    try t.expect(st.duskSelIdx() != null and st.jamSelPlayable());

    // ... and one PAST the last is no slot at all: not playable, so
    // 'i'/'o' keep reaching the keymap there
    st.ins_sel = st.secBase(.dusk) + duskm.PATCHES;
    try t.expect(!st.jamSelPlayable());
}

// s178 (m64): the song line's play position is HEX, as the SONG pages'
// ORD/POS columns and the grids' row numbers are — `ORD 11 ROW 30` was
// decimal beside a hex PAT chip, and read as $11/$30 it pointed elsewhere.
test "the song line's play position: ORD and ROW in hex, the IT total too" {
    const t = std.testing;
    var buf: [160]u8 = undefined;

    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    var orders = [_]u8{0} ** 31;
    m.orders = &orders;
    var st = State{};
    st.module = &m;
    st.playing = true;
    st.play_order = 11;
    st.play_row = 30;
    try t.expect(std.mem.startsWith(u8, headerInfo(&st, &buf), "ORD 0B/1F ROW 1E  "));
    st.playing = false; // stopped: no position at all
    try t.expect(std.mem.indexOf(u8, headerInfo(&st, &buf), "ORD") == null);

    const bytes = try std.fs.cwd().readFileAlloc(t.allocator, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer t.allocator.free(bytes);
    const sm = try swmod.load(t.allocator, bytes);
    defer sm.deinit(); // frees the module itself
    var sw = State{};
    sw.swm = sm;
    sw.playing = true;
    sw.play_order = 11;
    sw.play_row = 30;
    try t.expect(std.mem.startsWith(u8, headerInfo(&sw, &buf), "ORD 0B ROW 1E  SID-WIZARD"));
}

test "XXXIV.3: the clip chip says what ALT+P would paste, in the room there is" {
    const t = std.testing;
    var buf: [160]u8 = undefined;
    var km = kb_mod.default();
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    var st = State{ .km = &km, .module = m };
    try t.expectEqualStrings("", clipChip(&st, 99, &buf)); // nothing copied

    // an IT block, the cursor on an IT channel: it lands whole
    var h = clipfile.Header{};
    clipfile.setText(&h.kind, "it");
    clipfile.setText(&h.at, "P13 00-05");
    clipfile.setText(&h.size, "4 CH x 6");
    st.clip = h;
    try t.expectEqualStrings("  IT CLIP P13 00-05 4 CH x 6", clipChip(&st, 99, &buf));
    // ... on a SID column only its notes do, and the chip names the other verb
    st.sid_mask = 1;
    try t.expectEqualStrings("  IT CLIP P13 00-05 4 CH x 6 -> NOTES ONLY, ALT+T TRANSLATES", clipChip(&st, 99, &buf));
    try t.expectEqualStrings("  IT CLIP P13 00-05 -> NOTES ONLY", clipChip(&st, 40, &buf));
    try t.expectEqualStrings("  CLIP P13 00-05", clipChip(&st, 20, &buf));
    try t.expectEqualStrings("", clipChip(&st, 10, &buf));
    // SD and SW are kin
    clipfile.setText(&st.clip.?.kind, "swm");
    try t.expectEqualStrings("  SW CLIP P13 00-05 4 CH x 6 -> NOTES + FX, ALT+S SETS THE INSTRUMENT", clipChip(&st, 99, &buf));
    // the key is the live layout's: with none, none is named
    st.km = null;
    try t.expectEqualStrings("  SW CLIP P13 00-05 4 CH x 6 -> NOTES + FX", clipChip(&st, 99, &buf));

    // an instrument reads the same on both pages, and nowhere else
    h = .{};
    clipfile.setText(&h.at, "W03");
    clipfile.setText(&h.name, "BASS");
    st.clip = h;
    try t.expectEqualStrings("  CLIP W03 BASS", clipChip(&st, 99, &buf));
    st.setPage(.instruments);
    try t.expectEqualStrings("  CLIP W03 BASS", clipChip(&st, 99, &buf));
    try t.expectEqualStrings("  CLIP W03", clipChip(&st, 12, &buf));
    st.setPage(.mixer);
    try t.expectEqualStrings("", clipChip(&st, 99, &buf));
}

fn histFixture(ring: clipfile.Ring, rows: []const [5][]const u8, ages: []const i64) clipfile.History {
    var h = clipfile.History{ .ring = ring, .n = rows.len, .from = 1_000_000 };
    for (rows, ages, h.rows[0..rows.len]) |r, age, *d| {
        d.* = .{ .format = 1, .time = 1_000_000 - age };
        clipfile.setText(&d.ring, @tagName(ring));
        clipfile.setText(&d.at, r[0]);
        clipfile.setText(&d.size, r[1]);
        clipfile.setText(&d.name, r[2]);
        clipfile.setText(&d.song, r[3]);
    }
    return h;
}

/// The popup's own lines, off a canvas this wide.
fn histText(st: *const State, w: usize, h: usize, out: *[40][400]u8) ![]const []const u8 {
    const S = struct {
        var lines: [40][]const u8 = undefined;
    };
    var c = try TextCanvas.init(std.testing.allocator, w, h);
    defer c.deinit();
    drawHistPopup(&c, st);
    const all = try c.dumpAlloc(std.testing.allocator);
    defer std.testing.allocator.free(all);
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, all, '\n');
    while (it.next()) |line| {
        const s = std.mem.trim(u8, line, " ");
        if (s.len == 0) continue;
        @memcpy(out[n][0..s.len], s);
        S.lines[n] = out[n][0..s.len];
        n += 1;
    }
    return S.lines[0..n];
}

test "XXXIV.3b: a history row at 80 and at 150 columns" {
    const long = "a song with a very long name that nobody would type twice.swm";
    const notes = "C-5 D-5 E-5 F-5 G-5 A-5 B-5 C-6 D-6 E-6 F-6 G-6 A-6 B-6 C-7 D-7";
    var st = State{ .hist_popup = true };
    st.hist = histFixture(.pattern, &.{
        .{ "P13 00-05", "4 CH x 6", notes, long, "" },
        .{ "PC7 00-C7", "64 CH x 200", "(no notes)", "clear-sky.swm", "" },
    }, &.{ 0, 5 * 60 });
    var b: [40][400]u8 = undefined;

    // 80: where, size and age stand whole; the song's name gives way first,
    // the notes keep five, and none is cut in half
    var l = try histText(&st, 80, 24, &b);
    try std.testing.expectEqual(@as(usize, 4), l.len);
    try std.testing.expect(std.mem.indexOf(u8, l[0], " PATTERN HISTORY - 2 OF 16 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "P13 00-05  4 CH x 6     C-5 D-5 E-5 F-5 G-5  a song with a very") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "  0 s ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], "PC7 00-C7  64 CH x 200  (no notes) ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], " clear-sky.swm  5 min ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[3], " ENTER pastes  DEL removes  ESC ") != null);
    // 150: the popup is 96 wide, and more of the song's name stands
    l = try histText(&st, 150, 40, &b);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "C-5 D-5 E-5 F-5 G-5  a song with a very long name that nobo    0 s ") != null);

    // short names: nobody gives way, the name stands beside its number
    st.hist = histFixture(.sw, &.{
        .{ "W0A", "36 bytes + chord", "ORGANGLI", "clear-sky.swm", "" },
        .{ "S03", "44 bytes", "BASS", "60minuteman.swm", "" },
        .{ "?", "", "(damaged)", "", "" },
    }, &.{ 90, 3 * 3600, 26 * 3600 });
    l = try histText(&st, 80, 24, &b);
    try std.testing.expect(std.mem.indexOf(u8, l[0], " S## / W## HISTORY - 3 OF 16 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "W0A  ORGANGLI   36 bytes + chord ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], " clear-sky.swm  1 min ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], "S03  BASS       44 bytes ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], " 60minuteman.swm    3 h ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[3], "?    (damaged) ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[3], " 1 day ") != null);
}

test "XXXIV.3c: a table's row and chip show whose it is, how many rows, and the first of them" {
    const rows = "88 00 00  10 40 00  38 F0 00  38 10 00  FE 02 00  00 00 00";
    var st = State{ .hist_popup = true };
    st.hist = histFixture(.sw_pulse, &.{
        .{ "W03", "12 rows", rows, "clear-sky.swm", "" },
        .{ "W08", "1 row", "88 10 00", "60minuteman.swm", "" },
    }, &.{ 0, 5 * 60 });
    clipfile.setText(&st.hist.rows[0].ins, "BASSLINE");
    clipfile.setText(&st.hist.rows[1].ins, "CUTE MEL");
    var b: [40][400]u8 = undefined;
    // 80: two rows at least, whole ones
    var l = try histText(&st, 80, 24, &b);
    try std.testing.expect(std.mem.indexOf(u8, l[0], " PULSE TABLE HISTORY - 2 OF 16 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "W03  BASSLINE  12 rows  88 00 00  10 40 00  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], " clear-sky.swm    0 s ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], "W08  CUTE MEL  1 row    88 10 00  ") != null);
    l = try histText(&st, 150, 40, &b);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "88 00 00  10 40 00  38 F0 00  38 10 00  ") != null);

    // the chip, on the instruments page and beside a grid
    var buf: [160]u8 = undefined;
    st.hist_popup = false;
    st.clip = st.hist.rows[0];
    st.setPage(.instruments);
    try std.testing.expectEqualStrings("  CLIP W03 PULSE BASSLINE  12 rows  88 00 00  10 40 00  38 F0 00", clipChip(&st, 99, &buf));
    try std.testing.expectEqualStrings("  CLIP W03 PULSE BASSLINE  12 rows  88 00 00", clipChip(&st, 50, &buf));
    try std.testing.expectEqualStrings("  CLIP W03 PULSE BASSLINE  12 rows", clipChip(&st, 40, &buf));
    try std.testing.expectEqualStrings("  CLIP W03 PULSE BASSLINE", clipChip(&st, 30, &buf));
    try std.testing.expectEqualStrings("  CLIP W03", clipChip(&st, 20, &buf));
    try std.testing.expectEqualStrings("", clipChip(&st, 5, &buf));

    st.hist_popup = true;
    st.hist = histFixture(.sw_chord, &.{.{ "05", "4 notes, LOOP", "+0 +4 +7 -5", "clear-sky.swm", "" }}, &.{0});
    l = try histText(&st, 80, 24, &b);
    try std.testing.expect(std.mem.indexOf(u8, l[0], " CHORD TABLE HISTORY - 1 OF 16 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "05  4 notes, LOOP  +0 +4 +7 -5 ") != null);
    st.clip = st.hist.rows[0];
    try std.testing.expectEqualStrings("  CLIP CHORD 05  4 notes, LOOP  +0 +4 +7 -5", clipChip(&st, 99, &buf));
}

test "XXXIV.3b: the fullest history fits 80x24 whole, and an empty one names the way back" {
    var st = State{ .hist_popup = true };
    // every text as long as the header can hold it, and a clock that is behind
    const x = "X" ** 64;
    const rows: [clipfile.KEEP][5][]const u8 = @splat(.{ x[0..16], x[0..24], x, x, "" });
    const ages: [clipfile.KEEP]i64 = @splat(400 * 24 * 3600);
    st.hist = histFixture(.sample, &rows, &ages);
    st.hist.rows[0].time = 2_000_000;
    var b: [40][400]u8 = undefined;
    var l = try histText(&st, 80, 24, &b);
    try std.testing.expectEqual(@as(usize, clipfile.KEEP + 2), l.len);
    for (l[1 .. l.len - 1]) |line| {
        // nothing over the frame, and where it was stands whole
        try std.testing.expect(std.mem.startsWith(u8, line, "│") and std.mem.endsWith(u8, line, "│"));
        try std.testing.expect(std.mem.indexOf(u8, line, "  " ++ "X" ** 16 ++ "  X") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, l[1], " 0 s ") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], " 400 days ") != null);

    const km = kb_mod.default();
    st.km = &km;
    st.hist.n = 0;
    st.hist.n_out = 2;
    l = try histText(&st, 80, 24, &b);
    try std.testing.expectEqual(@as(usize, 3), l.len);
    try std.testing.expect(std.mem.indexOf(u8, l[1], "nothing left - ^Z brings back what DEL removed") != null);
    try std.testing.expect(std.mem.indexOf(u8, l[2], " ENTER pastes  DEL removes  ^Z brings back  ESC ") != null);
}
