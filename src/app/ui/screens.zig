//! THE SCREEN LIST (m64, session 20) — where the app's screens live and
//! how you walk between them. A pure movy-free reducer in the form-kit
//! mold, so the navigation model is unit-tested away from any drawing.
//!
//! The old shape was an LSDJ 3x3 map with Ctrl+arrows moving a cursor in
//! two dimensions. m64 straightened it: the screens are ONE VERTICAL
//! COLUMN, and the two you actually work in share a rung.
//!
//!     PROJECT
//!     SONG    │ SWM SONG        <- ... and inside this one (co-play)
//!     PATTERN │ INSTRUMENTS     <- TAB flips inside this rung
//!     VOLUME/FX
//!     VISUALS
//!
//! Three rules, and everything else follows:
//!
//!   1. Ctrl+Up/Down walk the RUNGS and nothing else. No wrap, so the
//!      ends are somewhere you can feel without looking.
//!   2. A two-faced rung is STICKY, and each one remembers its OWN
//!      face: leaving the work rung and coming back returns to the half
//!      you were last in, and it does that without dragging the song
//!      rung's face along with it. (One shared `half` conflated two
//!      unrelated questions — "notes or sounds" and "IT or SID" — so
//!      walking up from INSTRUMENTS would have landed on the SWM song.)
//!   3. TAB FLIPS THE FACE OF THE RUNG YOU ARE STANDING ON. On a rung
//!      with one face it means "the notes" instead (SHIFT+TAB, "the
//!      sounds") — which is the old rule, unchanged, because on the work
//!      rung the two readings coincide exactly.
//!
//! Why the pairs are rungs and not extra stops: the notes and the sounds
//! are one activity with two faces, and so are a duet's two orderlists.
//! Walking the list is for going somewhere ELSE.
//!
//! WHICH FACES EXIST is the session's business, not this file's: the
//! song rung has an IT face only while there is an IT song and an SWM
//! face only while there is a `.swm`, so main.zig publishes availability
//! with `setFaces` and the cursor never lands on a screen with nothing
//! behind it (the *YOU CAN ONLY EDIT WHAT YOU CAN SEE* rule, one level
//! up from a field).

const std = @import("std");

pub const Page = enum { project, song, song_swm, pattern, instruments, mixer, mixer_fx, visualizer };

pub const ROWS = [_][2]Page{
    .{ .project, .project },
    .{ .song, .song_swm }, // THE ARRANGE RUNG — IT | SWM, in co-play
    .{ .pattern, .instruments }, // THE WORK RUNG
    .{ .mixer, .mixer_fx }, // THE CONSOLE RUNG — the strips | the sends
    .{ .visualizer, .visualizer },
};

/// The rung holding both working screens (TAB's home).
pub const WORK_ROW: usize = 2;
/// ... and the console's, whose second face is the send FX (M32).
pub const MIX_ROW: usize = 3;
/// ... and the one holding the two orderlists.
pub const SONG_ROW: usize = 1;

/// Where a page sits: `.{ half, rung }`. A single-screen rung answers
/// with half 0, but moving THROUGH it never touches the sticky half —
/// see Cursor.move, which only ever changes the rung.
pub fn cellOf(p: Page) [2]usize {
    return switch (p) {
        .project => .{ 0, 0 },
        .song => .{ 0, SONG_ROW },
        .song_swm => .{ 1, SONG_ROW },
        .pattern => .{ 0, WORK_ROW },
        .instruments => .{ 1, WORK_ROW },
        .mixer => .{ 0, MIX_ROW },
        .mixer_fx => .{ 1, MIX_ROW },
        .visualizer => .{ 0, 4 },
    };
}

/// IS THIS THE CONSOLE? The mixer and its send-FX faces are ONE
/// screen wearing two (M32) — same strips, same cursor idiom, same
/// keys — so every behaviour that means *the console* asks THIS rather
/// than naming a page. Hand-written page lists are how the FX face got
/// frozen meters and dead auto-repeat in its first evening (s65): the
/// list said `.mixer`, and there was suddenly another face that meant
/// the same thing.
pub fn isConsole(p: Page) bool {
    return p == .mixer or p == .mixer_fx;
}

pub fn title(p: Page) []const u8 {
    return switch (p) {
        .project => "PROJECT",
        .song => "SONG",
        .song_swm => "SWM SONG",
        .pattern => "PATTERN",
        .instruments => "INSTRUMENTS",
        .mixer => "THE MIXER",
        .mixer_fx => "MIXER FX",
        .visualizer => "VISUALIZER",
    };
}

/// Which faces exist at all, two bits per rung (`row*2 + half`). The
/// default is every rung's first face plus the work rung's second — the
/// shape a session with no `.swm` has, which is why an IT-only tracker
/// behaves exactly as it did before the song rung grew a twin.
pub const DEFAULT_FACES: u16 = blk: {
    var m: u16 = 0;
    for (0..ROWS.len) |r| m |= 1 << @as(u4, @intCast(r * 2));
    m |= 1 << @as(u4, @intCast(WORK_ROW * 2 + 1));
    // the console's FX face is always there: the room always has one
    m |= 1 << @as(u4, @intCast(MIX_ROW * 2 + 1));
    break :blk m;
};

/// The cursor over the list. Each rung keeps its OWN remembered face —
/// that is rule 2, in one array.
pub const Cursor = struct {
    halves: [ROWS.len]u8 = @splat(0),
    row: usize = WORK_ROW, // home = PATTERN
    faces: u16 = DEFAULT_FACES,

    fn has(self: Cursor, row: usize, half: usize) bool {
        return (self.faces >> @intCast(row * 2 + half)) & 1 != 0;
    }

    /// The face this rung currently shows: the remembered one when it
    /// exists, otherwise whichever one does.
    fn halfAt(self: Cursor, row: usize) usize {
        const want = @min(self.halves[row], 1);
        if (self.has(row, want)) return want;
        if (self.has(row, 1 - want)) return 1 - want;
        return 0; // a rung with no faces at all: the headless shot path
    }

    /// Does this rung have two faces right now (so TAB flips it)?
    pub fn isPair(self: Cursor, row: usize) bool {
        return self.has(row, 0) and self.has(row, 1);
    }

    pub fn page(self: Cursor) Page {
        const r = @min(self.row, ROWS.len - 1);
        return ROWS[r][self.halfAt(r)];
    }

    /// Publish whether a rung's two faces exist. A face that goes away
    /// under the cursor takes its memory with it, so getting it back
    /// leaves you where you actually are rather than teleporting you
    /// onto a screen you last saw three files ago.
    pub fn setFaces(self: *Cursor, row: usize, half0: bool, half1: bool) void {
        if (row >= ROWS.len) return;
        const bit0: u16 = @as(u16, 1) << @intCast(row * 2);
        const bit1: u16 = bit0 << 1;
        self.faces = (self.faces & ~(bit0 | bit1)) |
            (if (half0) bit0 else 0) | (if (half1) bit1 else 0);
        if (!self.has(row, @min(self.halves[row], 1))) self.halves[row] = 0;
    }

    pub fn setPage(self: *Cursor, p: Page) void {
        const cell = cellOf(p);
        self.row = cell[1];
        self.halves[cell[1]] = @intCast(cell[0]);
    }

    /// Walk the rungs; clamps at the ends (the list does not wrap).
    pub fn move(self: *Cursor, dy: i8) Page {
        const ny = @as(i32, @intCast(self.row)) + dy;
        if (ny >= 0 and ny < ROWS.len) self.row = @intCast(ny);
        return self.page();
    }

    /// TAB (`want` = .pattern) and SHIFT+TAB (`want` = .instruments).
    /// Rule 3: standing on a two-faced rung, both FLIP it; standing
    /// anywhere else, they name where to go.
    pub fn toggleWork(self: *Cursor, want: Page) void {
        if (self.isPair(self.row)) {
            self.halves[self.row] = 1 - @as(u8, @intCast(self.halfAt(self.row)));
            return;
        }
        self.setPage(want);
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

// ------------------------------------------------------- THE FILE MODE
//
// (s42, m64's four) Which editing SYSTEM this session is. [IT] and
// [SWM] are the COMPATIBILITY modes (a bare file in, the same bare
// file out, nothing the format cannot hold); [DUET] is the duet — the
// only mode that manages free S## SID instruments; [CO] is co-play
// (IT + SWM; the either/or rule keeps its IT free of SD columns).
// Every gate asks ONE derivation — the header badge, the rack's
// buttons, the add verbs, the save verb — so the rules cannot drift.

pub const FileMode = enum {
    it,
    swm,
    zon,
    co,

    pub fn label(self: FileMode) []const u8 {
        return switch (self) {
            .it => "[IT]",
            .swm => "[SWM]",
            // the duet wears the PROJECT's name, not its extension
            // (m64's rename, same session): the session type is DUET,
            // .zon is merely the file it saves as
            .zon => "[DUET]",
            .co => "[CO]",
        };
    }
};

/// WHICH SYNTH FAMILIES HAVE AN INSTANCE (s107, m64's ruling). A
/// second session-shape fact beside the FILE MODE, and for the same
/// reason: some roads may only be walked where the thing they act on
/// EXISTS. The rack's D##/K## sections are arm-driven (`secExists`:
/// *wherever the DUST editor exists, an INSTANCE exists — no armed
/// slot, no section*), so a patch may only be imported into a family
/// that is armed: without one there is no section to land in, no
/// editor to open and nothing to play it. Kept per family, because
/// arming DUSK must not open the door to D## patches.
pub const Arms = struct {
    dust: bool = false,
    dusk: bool = false,

    pub fn any(self: Arms) bool {
        return self.dust or self.dusk;
    }
};

/// The one derivation, pure so the session side and the UI mirrors ask
/// the same formula. CONTENT decides, not the file on disk: an .swm
/// wrapped by a .zon still EDITS as [SWM] (bank instruments, SW
/// channels) — the wrapper only changes what `^S` writes, and the
/// cockpit's PROJECT row shows it. A rig, a loose S## pool or an open
/// .zon all make the duet shape; the bare launch's template rig lands
/// there from the first frame.
/// `pool_used` is the pool's CONTENT count, never `sid_pool.len` —
/// since VIII.3b the S## address space is 36 slots in every session,
/// including a bare `.it`, so the length stopped answering "does this
/// session carry SID instruments".
pub fn deriveFileMode(
    has_it: bool,
    has_swm: bool,
    zon_open: bool,
    rig_active: bool,
    pool_used: usize,
    /// ANY synth slot armed — DUST or DUSK (XIV joined XIII here): both
    /// keep their sound in the `.zon`, so either one makes the duet
    /// shape and neither may fall back to a bare `.it`.
    synth_armed: bool,
) FileMode {
    if (has_swm) return if (has_it) .co else .swm;
    if (zon_open or rig_active or pool_used > 0 or synth_armed) return .zon;
    return if (has_it) .it else .zon;
}

test "file mode: an armed DUST slot IS a duet (XIII)" {
    // A DUST slot's sound lives in the patch bank, and an `.it` has
    // nowhere to put one — so a session with a slot armed can only be
    // the shape that saves a `.zon`. Without this the mode could fall
    // back to `[IT]` (park the last chip, no project open yet) and the
    // next `^S` would write a bare `.it` and drop the synth on the floor.
    try t.expectEqual(FileMode.zon, deriveFileMode(true, false, false, false, 0, true));
    // ... and parking every slot hands the bare song back
    try t.expectEqual(FileMode.it, deriveFileMode(true, false, false, false, 0, false));
    // an `.swm` still wins: DUST is refused in that shape entirely
    try t.expectEqual(FileMode.swm, deriveFileMode(false, true, false, false, 0, true));
}

test "file mode: m64's four, from the session shape" {
    // the compatibility modes: a bare file, nothing else
    try t.expectEqual(FileMode.it, deriveFileMode(true, false, false, false, 0, false));
    try t.expectEqual(FileMode.swm, deriveFileMode(false, true, false, false, 0, false));
    // co-play: both songs; an swm always wins over the duet facts
    try t.expectEqual(FileMode.co, deriveFileMode(true, true, false, false, 0, false));
    try t.expectEqual(FileMode.co, deriveFileMode(true, true, true, true, 3, false));
    // the duet shape: an open .zon, a rig, or a loose pool each make it
    try t.expectEqual(FileMode.zon, deriveFileMode(true, false, true, false, 0, false));
    try t.expectEqual(FileMode.zon, deriveFileMode(true, false, false, true, 0, false));
    try t.expectEqual(FileMode.zon, deriveFileMode(true, false, false, false, 2, false));
    // the bare launch (template duet) carries a rig from the first frame
    try t.expectEqual(FileMode.zon, deriveFileMode(true, false, false, true, 0, false));
    // an swm wrapped by a .zon still EDITS as [SWM]
    try t.expectEqual(FileMode.swm, deriveFileMode(false, true, true, false, 0, false));
    // nothing at all (unreachable in practice) reads as the duet
    try t.expectEqual(FileMode.zon, deriveFileMode(false, false, false, false, 0, false));
}

test "screen list: vertical only, and it does not wrap" {
    var c = Cursor{};
    try t.expectEqual(Page.pattern, c.page()); // home
    try t.expectEqual(Page.song, c.move(-1));
    try t.expectEqual(Page.project, c.move(-1));
    try t.expectEqual(Page.project, c.move(-1)); // the top is the top
    try t.expectEqual(Page.song, c.move(1));
    try t.expectEqual(Page.pattern, c.move(1));
    try t.expectEqual(Page.mixer, c.move(1));
    try t.expectEqual(Page.visualizer, c.move(1));
    try t.expectEqual(Page.visualizer, c.move(1)); // ... and the bottom
}

// Rule 2. The whole point of the shared rung: ^DOWN from SONG lands on
// the screen you were last WORKING in, not on whichever one a table
// names first.
test "screen list: the work rung is sticky in both halves" {
    var c = Cursor{};
    c.setPage(.instruments);
    _ = c.move(-1); // SONG
    try t.expectEqual(Page.song, c.page());
    _ = c.move(1);
    try t.expectEqual(Page.instruments, c.page()); // came back to the sounds
    _ = c.move(1); // VOLUME/FX
    _ = c.move(-1);
    try t.expectEqual(Page.instruments, c.page()); // ... from below too

    c.setPage(.pattern);
    _ = c.move(-2);
    _ = c.move(2);
    try t.expectEqual(Page.pattern, c.page()); // and the notes stay the notes
}

// Rule 3. Each key is named by where it takes you from somewhere else;
// standing inside the rung, both are the flip.
test "screen list: TAB is the notes, SHIFT+TAB is the sounds, both flip" {
    var c = Cursor{};
    c.setPage(.visualizer);
    c.toggleWork(.pattern);
    try t.expectEqual(Page.pattern, c.page());
    c.toggleWork(.pattern); // standing on it: flip
    try t.expectEqual(Page.instruments, c.page());
    c.toggleWork(.pattern);
    try t.expectEqual(Page.pattern, c.page());

    c.setPage(.project);
    c.toggleWork(.instruments);
    try t.expectEqual(Page.instruments, c.page());
    c.toggleWork(.instruments); // standing on it: flip
    try t.expectEqual(Page.pattern, c.page());
    c.toggleWork(.instruments);
    try t.expectEqual(Page.instruments, c.page());

    // a toggle also leaves the rung STICKY where it put you
    c.toggleWork(.pattern); // -> instruments' twin, the notes
    _ = c.move(-1);
    _ = c.move(1);
    try t.expectEqual(Page.pattern, c.page());
}

test "the console is every face of its own rung" {
    // whatever the console rung holds IS the console — so a new face
    // cannot be added without this answering for it
    for (ROWS[MIX_ROW]) |p| try t.expect(isConsole(p));
    // ... and nothing else is
    for (std.enums.values(Page)) |p| {
        const on_rung = cellOf(p)[1] == MIX_ROW;
        try t.expectEqual(on_rung, isConsole(p));
    }
}

test "screen list: every page has a cell, and the cell answers with it" {
    for (std.enums.values(Page)) |p| {
        var c = Cursor{};
        c.setFaces(SONG_ROW, true, true); // co-play: both orderlists exist
        c.setPage(p);
        try t.expectEqual(p, c.page());
        try t.expect(title(p).len > 0);
    }
    // exactly three rungs have two faces: the work pair, the two
    // orderlists, and the console's strips | sends (M32)
    for (ROWS, 0..) |r, i| {
        if (i == WORK_ROW or i == SONG_ROW or i == MIX_ROW) {
            try t.expect(r[0] != r[1]);
        } else {
            try t.expectEqual(r[0], r[1]);
        }
    }
}

// m64's session-24 ask: in CO-PLAY the two orderlists are one activity
// with two faces, exactly like the notes and the sounds, so TAB flips
// them — and it does that WITHOUT the work rung's face coming along.
test "screen list: the song rung is its own pair, with its own memory" {
    var c = Cursor{};
    c.setFaces(SONG_ROW, true, true);
    c.setPage(.instruments); // the work rung remembers the SOUNDS...
    _ = c.move(-1);
    try t.expectEqual(Page.song, c.page()); // ... and the song rung the IT face
    c.toggleWork(.pattern); // TAB, standing on a pair: flip THIS rung
    try t.expectEqual(Page.song_swm, c.page());
    c.toggleWork(.instruments); // SHIFT+TAB flips it back, same rule
    try t.expectEqual(Page.song, c.page());
    c.toggleWork(.pattern);
    try t.expectEqual(Page.song_swm, c.page());

    _ = c.move(1); // down to the work rung: still the SOUNDS
    try t.expectEqual(Page.instruments, c.page());
    _ = c.move(-1); // ... and back up: still the SWM face
    try t.expectEqual(Page.song_swm, c.page());
}

// An IT-only session must behave EXACTLY as it did before the twin
// existed: one face, so TAB means "the notes" again.
test "screen list: one face on the song rung and TAB is the old rule" {
    var c = Cursor{};
    c.setPage(.song);
    try t.expectEqual(Page.song, c.page());
    c.toggleWork(.pattern);
    try t.expectEqual(Page.pattern, c.page());
    c.setPage(.song);
    c.toggleWork(.instruments);
    try t.expectEqual(Page.instruments, c.page());

    // an SWM-ONLY session has no IT face at all: the rung shows the one
    // it has, without anyone having to route around it
    var s = Cursor{};
    s.setFaces(SONG_ROW, false, true);
    _ = s.move(-1);
    try t.expectEqual(Page.song_swm, s.page());
    s.toggleWork(.pattern); // one face again: TAB names where to go
    try t.expectEqual(Page.pattern, s.page());
}

// --------------------------------------------------------- THE ZONES
//
// IX.4, m64's ask: *"we need a way to comfortably switch between IT and
// SID in the patternview ... on the MIXER page we can go 3 parts: IT
// channels, SID channels, master."*
//
// SPLIT (rig.zig § SPLIT) already answers half of that question: it PINS
// the scarce SID columns to the right edge so the many IT columns scroll
// underneath them, and its own comment says it *"needs NO crossing key"*
// — which is true of the VIEW and was never true of the CURSOR. At four
// PCM columns walking across was four presses and nobody noticed; at
// sixteen it is sixteen. **The split makes the far side visible; this
// makes it reachable.**
//
// A zone is a run of adjacent indices that mean the same KIND of thing —
// PCM columns, SID columns, the console's output section. One vocabulary
// serves both pages because both are a single cursor walking a single
// list, which is the same reason the mixer draws its pin the way the
// grid does.

// Five since XIV.b+: the console's walk can hold CH strips, chips,
// DUST's four, DUSK's eight and the pinned output — the grid itself
// still uses four (IT / DUSK / DUST / SID).
pub const MAX_ZONES = 5;

/// Where a jump lands: the index, and which zone it belongs to (the
/// caller wants both — one to move the cursor, one to name it).
pub const ZoneHop = struct { idx: usize, zone: usize };

/// Which zone `idx` stands in. `starts` is the first index of each zone,
/// ascending, beginning at 0 — so `&.{0}` is one zone and `&.{0, 16}` is
/// two. An index past the end belongs to the last zone.
pub fn zoneOf(idx: usize, starts: []const usize) usize {
    var z: usize = 0;
    for (starts, 0..) |s, i| {
        if (idx >= s) z = i;
    }
    return z;
}

/// THE ZONE JUMP. Walks `dir` zones from wherever `idx` stands and
/// answers where to land — `home[z]` if that remembered index still
/// falls inside zone `z`, else the zone's first index. **It WRAPS**
/// (m64's ruling; TAB's rack cycle is the precedent — a cycle you can
/// fall out of is a key that sometimes does nothing).
///
/// null = there is only one zone, which is not a failure the caller
/// should paper over: it is the moment to say WHY (no chip is on, or
/// this grid has one kind of column), so the key explains itself
/// instead of feeling broken.
pub fn zoneJump(
    idx: usize,
    dir: i2,
    n: usize,
    starts: []const usize,
    home: []const usize,
) ?ZoneHop {
    if (starts.len < 2 or n == 0) return null;
    const from = zoneOf(idx, starts);
    const z = if (dir > 0)
        (from + 1) % starts.len
    else
        (from + starts.len - 1) % starts.len;
    const first = @min(starts[z], n - 1);
    const end = if (z + 1 < starts.len) @min(starts[z + 1], n) else n;
    if (z < home.len and home[z] > first and home[z] < end)
        return .{ .idx = home[z], .zone = z };
    return .{ .idx = first, .zone = z };
}

// --------------------------------------------------- the wrapped button row

// --------------------------------------------------- THE SLOT'S VERBS
//
// VIII.3b, m64's ask: *"the user chooses a sample by number and THERE
// can do: CLEAR, LOAD SAMPLE, SAVE."* Under THE SLOT LAW a slot is a
// permanent address, so the verbs that act on ONE of them belong on the
// detail pane beside s39's `[SAVE]` — not on the rack's bottom button
// row, where you are standing on no slot at all (which is exactly why
// COPY and DELETE were kept off it in s45).
//
// The VOCABULARY lives here, once, because three editors wear it: the
// SWI header grid, the sample grid and the I## grid. Each of those owns
// its own cursor stops (their arrow navigation is their own), and each
// picks the SET its slot kind can honour — an `I##` has no file format
// of its own, so it gets the two verbs that need none.

pub const SlotBtn = enum {
    clear,
    clear_notes,
    load,
    save,
    /// M40: open THE SAMPLE SURGERY on this P## — the sample pane's
    /// own fifth verb (only PCM has data ops to run).
    edit,
    /// XVIII.h: show or hide THE SCOPE. The odd one out — it acts on
    /// the PAGE and not on the slot — and it is here because that is
    /// where the hand already is: the band shows what the keyboard
    /// plays, which is the slot this pane is standing on. m64 moved it
    /// off the rack's button row for exactly the reason LOAD and SAVE
    /// left it in VIII.3b: down there you are standing on no slot.
    osc,
    /// XXXI THE WAV SHEET: this instrument rendered as a multisample
    /// wav (16/32 keys in equal slices, for the M8 or a DAW). The first
    /// verb of THE BOTTOM ROW (`RARE_BTNS`), never of the title row.
    sheet,

    pub fn label(self: SlotBtn) []const u8 {
        return switch (self) {
            .clear => "CLEAR",
            .clear_notes => "CLR+NOTES",
            .load => "LOAD",
            .save => "SAVE",
            .edit => "EDIT",
            .osc => "OSC",
            .sheet => "SHEET",
        };
    }

    /// `[LABEL]` plus the space that follows it.
    pub fn width(self: SlotBtn) usize {
        return self.label().len + 3;
    }
};

/// The slot kinds that HAVE a file of their own (a `P##` is a `.wav`,
/// an `S##`/`W##` is a `.swi`), and the one that does not. The sample
/// pane's own set adds [EDIT] — do NOT grow SLOT_BTNS_FILE for it,
/// the SWI header pane draws that same array (M40's shared-array trap).
/// [OSC] closes every one of them (XVIII.h): it is not a slot verb, so
/// it never joins the kind's own set — it is APPENDED to whichever set
/// the pane draws, which is why it is always the last chip on the row
/// and why a pane that grows a verb does not have to think about it.
pub const SLOT_BTNS_FILE = [_]SlotBtn{ .clear, .clear_notes, .load, .save, .osc };
pub const SLOT_BTNS_SMP = [_]SlotBtn{ .clear, .clear_notes, .load, .save, .edit, .osc };
pub const SLOT_BTNS_PLAIN = [_]SlotBtn{ .clear, .clear_notes, .osc };

/// THE BOTTOM ROW (XXXI, m64's ruling 7): the rarer verbs, one button
/// row BELOW the first screen's contents on every instrument type —
/// P##'s sample page, I##'s GENERAL, the S## pane, D##'s and K##'s
/// VOICE. The title row keeps the slot verbs you reach for every day;
/// this one is where an "exotic" verb lands, so a new one is a line
/// here and its arm in `slotVerb`, and the five editors' cursor stops
/// walk whatever this array holds. Its own array, never one of the
/// `SLOT_BTNS_*` above (M40's shared-array trap).
pub const RARE_BTNS = [_]SlotBtn{.sheet};

/// [SHEET]'s hint line, ONE sentence for all five editors (the button
/// is the same verb wherever it stands). It fits the ▸ line at the
/// 80-column floor, 53 columns (GOTCHAS: the hint line's budget).
pub const SHEET_HINT = "SHEET: one wav of 16/32 notes, for a sampler or DAW";

/// Total width of a button block, for the "does it fit beside the
/// title text" question the detail panes ask.
pub fn slotBtnWidth(btns: []const SlotBtn) usize {
    var w: usize = 0;
    for (btns) |b| w += b.width();
    return w -| 1; // the last chip's trailing space is not needed (V.2b)
}

/// Where one chip in a wrapped row of them lands.
pub const Chip = struct { row: u8 = 0, x: u16 = 0 };

/// Lay fixed-width chips left to right into `w` columns, wrapping when
/// the next one would not fit; returns how many ROWS that took and
/// fills `out` with each chip's place.
///
/// The rack's button row got a fourth button in s45 and stopped fitting
/// its 22-column pane. Both the DRAW and `insview.listHeight` need this
/// answer, and a hint drawn on a row a list also ends on is a bug this
/// repo has already shipped once (GOTCHAS, s25) — so the geometry is one
/// function, tested here, rather than two walks that agree today.
///
/// V.2b, landed in the VIII refinements: a chip's width carries the
/// SPACE that follows it, and that space belongs BETWEEN chips — the one
/// that ENDS a row does not need it. Counting it cost a whole row
/// whenever the block came out one column over, which is exactly what
/// `[EXPAND +20] [SHRINK]` does at the rack's 21.
pub fn wrapChips(widths: []const usize, w: usize, out: []Chip) usize {
    var rows: usize = 1;
    var x: usize = 0;
    for (widths, 0..) |cw, i| {
        if (x > 0 and x + (cw -| 1) > w) {
            rows += 1;
            x = 0;
        }
        if (i < out.len) out[i] = .{ .row = @intCast(rows - 1), .x = @intCast(x) };
        x += cw;
    }
    return rows;
}

/// The same, in GROUPS: every group starts on a fresh row and wraps
/// inside itself.
///
/// The rack's row has two of them since the VIII refinements — the verbs
/// that FILL slots, and the pair that decides how far the list is
/// OPENED. `[EXPAND +20]` and `[SHRINK]` are one question with two
/// answers, so a wrap that put them on different rows (which the packing
/// alone will do the moment the first group is one chip shorter) would
/// read as two unrelated buttons.
pub fn wrapChipGroups(
    widths: []const usize,
    group_lens: []const usize,
    w: usize,
    out: []Chip,
) usize {
    var rows: usize = 0;
    var at: usize = 0;
    for (group_lens) |n| {
        if (n == 0) continue;
        const end = @min(at + n, widths.len);
        if (at >= end) break;
        const took = wrapChips(widths[at..end], w, if (at < out.len) out[at..] else out[0..0]);
        var i = at;
        while (i < @min(end, out.len)) : (i += 1) out[i].row += @intCast(rows);
        rows += took;
        at = end;
    }
    return @max(rows, 1);
}

test "THE ZONES: two halves on the grid, three on the console, and it wraps" {
    const none: []const usize = &.{};

    // ONE zone is not a jump — the caller owes the user a reason
    try t.expectEqual(@as(?ZoneHop, null), zoneJump(3, 1, 16, &.{0}, none));
    try t.expectEqual(@as(?ZoneHop, null), zoneJump(3, 1, 0, &.{ 0, 4 }, none));

    // the grid: sixteen PCM columns then three SID ones
    const grid: []const usize = &.{ 0, 16 };
    try t.expectEqual(@as(usize, 0), zoneOf(0, grid));
    try t.expectEqual(@as(usize, 0), zoneOf(15, grid));
    try t.expectEqual(@as(usize, 1), zoneOf(16, grid));
    try t.expectEqual(ZoneHop{ .idx = 16, .zone = 1 }, zoneJump(3, 1, 19, grid, none).?);
    // ... and BOTH directions cross the same seam, because two zones
    // make the key a toggle
    try t.expectEqual(ZoneHop{ .idx = 16, .zone = 1 }, zoneJump(3, -1, 19, grid, none).?);
    try t.expectEqual(ZoneHop{ .idx = 0, .zone = 0 }, zoneJump(17, 1, 19, grid, none).?);

    // the console: strips, chips, then the pinned output section
    const console: []const usize = &.{ 0, 16, 17 };
    try t.expectEqual(ZoneHop{ .idx = 16, .zone = 1 }, zoneJump(2, 1, 20, console, none).?);
    try t.expectEqual(ZoneHop{ .idx = 17, .zone = 2 }, zoneJump(16, 1, 20, console, none).?);
    try t.expectEqual(ZoneHop{ .idx = 0, .zone = 0 }, zoneJump(18, 1, 20, console, none).?); // wraps
    try t.expectEqual(ZoneHop{ .idx = 16, .zone = 1 }, zoneJump(17, -1, 20, console, none).?);

    // COMING BACK lands where you left, not at the zone's rail
    try t.expectEqual(ZoneHop{ .idx = 5, .zone = 0 }, zoneJump(17, 1, 19, grid, &.{ 5, 0 }).?);
    // ... but a remembered index the zone no longer holds is dropped
    // (IT CHANNELS moves under the memory, so it has to be checked)
    try t.expectEqual(ZoneHop{ .idx = 0, .zone = 0 }, zoneJump(17, 1, 19, grid, &.{ 40, 0 }).?);

    // a zone start past the end still answers inside the list
    try t.expectEqual(ZoneHop{ .idx = 3, .zone = 1 }, zoneJump(0, 1, 4, &.{ 0, 9 }, none).?);
}

test "THE SLOT'S VERBS: the two sets, and what they cost in columns" {
    // the file kinds get all four, an I## the two that need no file —
    // plus [OSC], which every set ends with and no set counts as its own
    try t.expectEqual(@as(usize, 5), SLOT_BTNS_FILE.len);
    try t.expectEqual(@as(usize, 3), SLOT_BTNS_PLAIN.len);
    try t.expectEqual(SlotBtn.osc, SLOT_BTNS_FILE[SLOT_BTNS_FILE.len - 1]);
    try t.expectEqual(SlotBtn.osc, SLOT_BTNS_SMP[SLOT_BTNS_SMP.len - 1]);
    try t.expectEqual(SlotBtn.osc, SLOT_BTNS_PLAIN[SLOT_BTNS_PLAIN.len - 1]);
    // [CLEAR] [CLR+NOTES] [LOAD] [SAVE] [OSC] = 8+12+7+7+6 - the last space
    try t.expectEqual(@as(usize, 39), slotBtnWidth(&SLOT_BTNS_FILE));
    try t.expectEqual(@as(usize, 25), slotBtnWidth(&SLOT_BTNS_PLAIN));
    // ... which is why the block wraps at the 80-column floor: the
    // detail pane is 55 wide there and the SWI title text ends at 35
    try t.expect(35 + slotBtnWidth(&SLOT_BTNS_FILE) > 55);
    // ... and does not at 120, where the pane is 95
    try t.expect(35 + slotBtnWidth(&SLOT_BTNS_FILE) <= 95);
    // every label fits its own `[..]` with room to spare in the pane
    for (SLOT_BTNS_FILE) |b| try t.expectEqual(b.label().len + 3, b.width());
    // THE BOTTOM ROW is its own array: no title-row set carries its verbs
    for (RARE_BTNS) |r| {
        for (SLOT_BTNS_SMP) |b| try t.expect(b != r);
        for (SLOT_BTNS_FILE) |b| try t.expect(b != r);
        for (SLOT_BTNS_PLAIN) |b| try t.expect(b != r);
    }
    try t.expectEqual(SlotBtn.sheet, RARE_BTNS[0]);
    try t.expect(SHEET_HINT.len <= 53);
}

test "wrapChips: the rack's own button row" {
    var out: [4]Chip = @splat(.{});
    // [LOAD] [NEW] [+I##] = 7 + 6 + 7, the row s42 shipped: it fits 21
    try t.expectEqual(@as(usize, 1), wrapChips(&.{ 7, 6, 7 }, 21, &out));
    try t.expectEqual(@as(u16, 13), out[2].x);
    // V.2b: with [IMPORT] (9) it still takes two rows, but THREE of the
    // four now share the first one — the third chip ends the row, so its
    // trailing space is not spent (7+6+9-1 = 21 exactly)
    try t.expectEqual(@as(usize, 2), wrapChips(&.{ 7, 6, 9, 7 }, 21, &out));
    try t.expectEqual(Chip{ .row = 0, .x = 0 }, out[0]);
    try t.expectEqual(Chip{ .row = 0, .x = 7 }, out[1]);
    try t.expectEqual(Chip{ .row = 0, .x = 13 }, out[2]);
    try t.expectEqual(Chip{ .row = 1, .x = 0 }, out[3]);
    // [IT] keeps its single row: LOAD + I##
    try t.expectEqual(@as(usize, 1), wrapChips(&.{ 7, 7 }, 21, &out));
    // a chip wider than the pane still gets a row of its own, never a
    // division by zero or an infinite wrap
    try t.expectEqual(@as(usize, 2), wrapChips(&.{ 7, 40 }, 21, &out));
    try t.expectEqual(@as(usize, 1), wrapChips(&.{}, 21, &out));
}

test "wrapChipGroups: the extent pair keeps its own row" {
    var out: [4]Chip = @splat(.{});
    // the instrument-mode row: [IMPORT] [+I##] / [EXPAND +20] [SHRINK].
    // Both groups fit their own line, and the pair lands together
    try t.expectEqual(@as(usize, 2), wrapChipGroups(&.{ 9, 7, 13, 9 }, &.{ 2, 2 }, 21, &out));
    try t.expectEqual(Chip{ .row = 0, .x = 0 }, out[0]);
    try t.expectEqual(Chip{ .row = 0, .x = 9 }, out[1]);
    try t.expectEqual(Chip{ .row = 1, .x = 0 }, out[2]);
    try t.expectEqual(Chip{ .row = 1, .x = 13 }, out[3]);
    // [EXPAND +20] [SHRINK] is 21 columns to the character — the whole
    // reason the trailing space stopped counting
    try t.expectEqual(@as(usize, 1), wrapChips(&.{ 13, 9 }, 21, &out));
    // the sample page has one chip in the first group; ungrouped packing
    // costs the same two rows but pulls EXPAND up beside IMPORT and
    // strands SHRINK alone, which is the reading the grouping prevents
    try t.expectEqual(@as(usize, 2), wrapChipGroups(&.{ 9, 13, 9 }, &.{ 1, 2 }, 21, &out));
    try t.expectEqual(Chip{ .row = 1, .x = 0 }, out[1]);
    try t.expectEqual(Chip{ .row = 1, .x = 13 }, out[2]);
    try t.expectEqual(@as(usize, 2), wrapChips(&.{ 9, 13, 9 }, 21, &out));
    try t.expectEqual(Chip{ .row = 0, .x = 9 }, out[1]); // ... EXPAND, pulled up
    try t.expectEqual(Chip{ .row = 1, .x = 0 }, out[2]); // ... SHRINK, stranded
    // an empty group is skipped, not a row of nothing
    try t.expectEqual(@as(usize, 1), wrapChipGroups(&.{ 13, 9 }, &.{ 0, 2 }, 21, &out));
}

// Closing the .swm while standing on its face must not leave the cursor
// pointing at a screen with nothing behind it — and re-opening one must
// not teleport you back onto a face you left three files ago.
test "screen list: a face that goes away takes its memory with it" {
    var c = Cursor{};
    c.setFaces(SONG_ROW, true, true);
    c.setPage(.song_swm);
    c.setFaces(SONG_ROW, true, false); // the .swm closed
    try t.expectEqual(Page.song, c.page());
    c.setFaces(SONG_ROW, true, true); // ... and a new one arrived
    try t.expectEqual(Page.song, c.page());
}
