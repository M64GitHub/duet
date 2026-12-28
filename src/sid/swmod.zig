//! SID-Wizard module loader — .swm/.sws/.swt/.swq, 1 to 4 SID chips.
//!
//! Byte-exact port of SWMconvert.c's ProcessSWMver1(): the file is
//! parsed BACKWARDS from EOF because every element trails its size
//! byte. Layout (after a 2-byte C64 load address):
//!
//!   header       64..69 bytes (magic, frame speed, counts, author)
//!   sequences    each: data bytes + 1 size byte  (subtunes x TRACKS)
//!   patterns     each: (size-1) data bytes + size byte + row-count
//!   instruments  each: identical to .swi bodies (swinst.parseBody)
//!   chord table  packed, chords separated by $7E/$7F
//!   tempo table  packed, programs end with a bit7-set byte
//!   funktempos   2 bytes per subtune [left, right]
//!
//! THE CHIP COUNT IS THE MAGIC'S FOURTH BYTE — 1/S/T/Q for mono /
//! Stereo / Trio / Quad (settings.cfg:29-40) — and it decides both the
//! track count (CHN_AMOUNT = 3 * SID_AMOUNT) and the HEADER LAYOUT.
//! The one field that drives every layout difference is the mute/solo
//! block: SW writes ONE BYTE PER CHANNEL, so it grows 3 -> 6 -> 9 -> 12
//! and shoves the rest of the header around it. At 6 channels it still
//! fits low, so 2SID puts it at 5..$A (over 1SID's highlight + the two
//! obsolete bytes) and re-homes highlight to $15 — into the gap
//! SWM-spec.src:50 reserved in so many words ("some bytes left for
//! later expansions (e.g.: 2SID version mute/solo bytes)"). At 9 and 12
//! it does not fit, so 3SID/4SID re-pack the whole header and grow it
//! to 65/69 bytes. See LAYOUTS — every offset there is settings.cfg's,
//! verified field-by-field against all 143 SW 1.97 module files.
//!
//! Patterns are DECODED to fixed 4-byte rows at load (the editable,
//! player-walked truth — one Row per musical row, so live edits never
//! shift memory under the audio thread). The variable-length byte
//! stream and its $7X packed-NOP RLE exist only at the file boundary:
//! this loader expands+decodes, swwriter.zig re-encodes. The raw
//! 64-byte header and the C64 load address are retained verbatim so a
//! load->write round trip is byte-identical. Numbering note: the
//! format is 1-based for patterns/instruments (orderlist $01 = first
//! pattern); we store 0-based arrays and map (n-1) at runtime.
//!
//! Spec: internal_docs/RESEARCH-SIDWIZARD.md. SID-Wizard is WTF-licensed
//! (Hermit / Mihaly Horvath) — ported with credit.

const std = @import("std");
const swinst = @import("swinst.zig");

pub const MAX_SUBTUNES = 32;
pub const MAX_CHORDS = 33; // chord numbers 1..32 + slot 0

/// SID-Wizard's own cap: SIDwizard-4SID ships and saves .swq.
pub const MAX_CHIPS = 4;
pub const VOICES = 3; // one SID = three oscillators
pub const MAX_TRACKS = MAX_CHIPS * VOICES; // CHN_AMOUNT at SID_AMOUNT=4
/// The 4SID header, the largest of the four — every raw_header is this
/// wide and only `layout.size` bytes of it are meaningful.
pub const MAX_HEADER = 69;

/// Every live sequence rides an allocation of AT LEAST this many bytes
/// (`allocSeq`/`freeSeq` are the only pair that may create or free one),
/// and only the slice LENGTH ever moves — the same contract as the IT
/// orderlist's ORDERS_CAP: the audio thread re-reads and bounds-checks
/// every byte, and the one thing it cannot survive is a moved pointer.
/// A file sequence is at most 255 bytes (its size is a byte), so the
/// allocation is exactly SEQ_CAP for anything a loader made.
pub const SEQ_CAP: usize = 256;
/// SID-Wizard's own editor stops at 126 bytes per sequence (and a jump
/// operand is 7 bits, so bytes past $7F could never be a loop target).
/// Edits refuse to GROW past this; shrinking an oversized foreign file
/// stays legal.
pub const SEQ_MAX: usize = 126;

/// Where the header's fields sit for a given chip count. Straight from
/// settings.cfg's `.if (SID_AMOUNT==n)` blocks (and SWM-spec.src for
/// 1SID); `mute` is the first byte of the one-per-channel mute/solo
/// block, and `sid_id` the first of the (chips-1) C64 SID-address
/// selector bytes — opaque hardware settings we carry verbatim.
pub const Layout = struct {
    magic: *const [4]u8,
    ext: []const u8,
    chips: u8,
    size: u8, // tuneheadersize
    fspeed: u8,
    defplen: u8,
    mute: u8,
    seqamo: u8,
    patamo: u8,
    insamo: u8,
    chordlen: u8,
    tempolen: u8,
    driver: u8,
    tuning: u8,
    hili: u8,
    sid_id: ?u8,
    author: u8,

    /// CHN_AMOUNT — one orderlist per track, per subtune.
    pub fn tracks(self: *const Layout) usize {
        return VOICES * @as(usize, self.chips);
    }

    /// `maxsubtuneamount + 1` — how many subtunes SID-Wizard itself
    /// gives this format, and the reason it is not one number: the C64
    /// runs out of memory, so the cap SHRINKS with the chip count
    /// (`SWM-spec.src:5` = `8-1` for 1SID, `settings.cfg:100/128/157` =
    /// `2-1`, `1-1`, `1-1`). **A 3SID or 4SID tune has exactly one
    /// subtune** — SID-Wizard's own `incSubt` refuses past the cap, and
    /// a file that carried more could not be opened in the editor it
    /// belongs to.
    pub fn maxSubtunes(self: *const Layout) usize {
        return switch (self.chips) {
            1 => 8,
            2 => 2,
            else => 1,
        };
    }

    /// `maxptnamount`: how many phrases SID-Wizard itself has room for
    /// (`SWM-spec.src:6`, `settings.cfg:101/129/158`). DUET plays all 127 a
    /// list can name, so a tune past this one is only heard here.
    pub fn maxPhrases(self: *const Layout) usize {
        return switch (self.chips) {
            1 => 100,
            2, 3 => 105,
            else => 102,
        };
    }
};

pub const LAYOUTS = [MAX_CHIPS]Layout{
    .{ .magic = "SWM1", .ext = ".swm", .chips = 1, .size = 64, .fspeed = 4, .defplen = 11, .mute = 8, .seqamo = 12, .patamo = 13, .insamo = 14, .chordlen = 15, .tempolen = 16, .driver = 19, .tuning = 20, .hili = 5, .sid_id = null, .author = 24 },
    .{ .magic = "SWMS", .ext = ".sws", .chips = 2, .size = 64, .fspeed = 4, .defplen = 11, .mute = 5, .seqamo = 12, .patamo = 13, .insamo = 14, .chordlen = 15, .tempolen = 16, .driver = 19, .tuning = 20, .hili = 21, .sid_id = 22, .author = 24 },
    .{ .magic = "SWMT", .ext = ".swt", .chips = 3, .size = 65, .fspeed = 4, .defplen = 5, .mute = 16, .seqamo = 6, .patamo = 7, .insamo = 8, .chordlen = 9, .tempolen = 10, .driver = 11, .tuning = 12, .hili = 13, .sid_id = 14, .author = 25 },
    .{ .magic = "SWMQ", .ext = ".swq", .chips = 4, .size = 69, .fspeed = 4, .defplen = 5, .mute = 17, .seqamo = 6, .patamo = 7, .insamo = 8, .chordlen = 9, .tempolen = 10, .driver = 11, .tuning = 12, .hili = 13, .sid_id = 14, .author = 29 },
};

/// The layout a file's magic names, or null for anything else.
pub fn layoutFor(magic: []const u8) ?*const Layout {
    if (magic.len < 4) return null;
    for (&LAYOUTS) |*l| {
        if (std.mem.eql(u8, magic[0..4], l.magic)) return l;
    }
    return null;
}

/// The layout an n-chip rig writes (n outside 1..4 clamps into range).
pub fn layoutForChips(chips: usize) *const Layout {
    return &LAYOUTS[@min(@max(chips, 1), MAX_CHIPS) - 1];
}

/// The extension an n-chip module belongs in — the magic's fourth byte
/// and the file name say the same thing.
pub fn extForChips(chips: usize) []const u8 {
    return layoutForChips(chips).ext;
}

pub const Header = struct {
    fspeed: u8, // 1..8 player calls per PAL frame
    highlight: u8,
    default_pattern_len: u8,
    driver_type: u8, // info only: 0 normal, 1 medium, 2 light, 3 extra, 4 bare, 5 demo (`driverName`)
    tuning_type: u8, // 0 = 440 Hz PAL (only one we implement for now)
    author: [40]u8,
};

pub const Pattern = struct {
    /// Decoded rows — the pattern's truth. The transport plays exactly
    /// these (the byte stream's $FF terminator == rows_data.len); the
    /// file's row-count byte below is display metadata and matches
    /// rows_data.len in every valid file.
    ///
    /// CAPACITY-BACKED since II.2 (the allocSeq move): a loader-made
    /// pattern sits in a `@max(ROWS_CAP, n)`-row allocation, so the
    /// LENGTH can move live under a running transport — the player
    /// bounds-checks every `rowAt` and never caches a length.
    rows_data: []Row,
    /// Row-count byte from the file (the C64 editor's pattern length).
    rows: u8,
    /// The rows it had before `releasePattern`: the audio thread may be
    /// reading one of them still, so they stay for whoever types here next.
    spare: ?[*]Row = null,

    pub fn rowAt(self: *const Pattern, i: usize) Row {
        return if (i < self.rows_data.len) self.rows_data[i] else .{};
    }

    /// THE PATTERN'S LENGTH, one accessor (M26). `rows_data.len` is the
    /// truth and `rows` the file's display byte; they agree in every
    /// valid file and `setPatternLen` keeps them agreeing — but a VIEW
    /// and an EDITOR reading a length two ways is the shape of a future
    /// bug, so nothing outside the loader/writer reads either field.
    pub fn len(self: *const Pattern) usize {
        return self.rows_data.len;
    }

    /// Has anybody typed in here yet? `false` = the slot is addressable
    /// but its rows are still THE SHARED SILENCE (see EMPTY_ROWS) — it
    /// still HAS a length, drawn and played as empty rows, so a phrase
    /// number is usable before anything creates it.
    pub fn live(self: *const Pattern) bool {
        return self.rows_data.ptr != &EMPTY_ROWS;
    }
};

/// The longest pattern the WRITER can emit (SWM-spec.src's 248 rows /
/// 249 stream bytes — swwriter enforces both). Also the row capacity
/// behind every loader-made pattern, so resizing is a length move.
pub const ROWS_CAP: usize = 248;

/// THE SHARED SILENCE, SW-shaped (M27) — the IT side's `EMPTY_CELLS`
/// argument, one row struct wide: an untyped-in phrase BORROWS this
/// read-only block at its own length, so publishing a materialized
/// phrase swaps a POINTER while the LENGTH stays put and the audio
/// thread can never read a torn slice into garbage. `const` on purpose:
/// a write path that skipped `materializePattern` faults in .rodata
/// instead of smearing a note across every empty phrase in the module.
pub const EMPTY_ROWS: [ROWS_CAP]Row = @splat(.{});

/// The borrowed block for an `n`-row empty phrase.
pub fn emptyRows(n: usize) []Row {
    return @constCast(EMPTY_ROWS[0..@min(n, ROWS_CAP)]);
}

/// The allocation behind every live pattern: `@max(ROWS_CAP, n)` rows,
/// so the length can move without the pointer ever moving (allocSeq's
/// contract, row-shaped). A zero-row source stays the empty slice —
/// degenerate patterns keep their old read-only behaviour.
pub fn allocPatternRows(a: std.mem.Allocator, src: []const Row) ![]Row {
    if (src.len == 0) return &.{};
    const buf = try a.alloc(Row, @max(ROWS_CAP, src.len));
    @memcpy(buf[0..src.len], src);
    return buf[0..src.len];
}

/// The other half of the allocPatternRows contract (freeSeq's shape):
/// edits never grow a pattern past ROWS_CAP (`setPatternLen` refuses),
/// so an oversize foreign pattern still has its original length and a
/// shorter one sits in a ROWS_CAP buffer.
pub fn freePatternRows(a: std.mem.Allocator, rows_data: []Row) void {
    if (rows_data.len == 0 or rows_data.ptr == &EMPTY_ROWS) return; // the shared silence is static
    a.free(rows_data.ptr[0..@max(ROWS_CAP, rows_data.len)]);
}

/// THE PHRASE AXIS (M26): the row axis of a COMBINATION on screen.
/// SW tracks are independent phrases with their own lengths — M15c made
/// the column the pattern, II.2 made the length editable per phrase — so
/// a grid that shows several at once runs to the LONGEST of them and
/// every column ends at its own. `ptns` is one 0-based pattern index per
/// shown track (the view's `swm_ptns`, sliced to the module's track
/// count); out-of-range and degenerate zero-row slots contribute
/// nothing, and the result is never 0, because a grid with no rows has
/// nowhere to put the cursor.
pub fn combinationRows(sm: *const SwModule, ptns: []const usize) usize {
    var rows: usize = 0;
    for (ptns) |pidx| {
        if (pidx >= sm.patterns.len) continue;
        rows = @max(rows, sm.patterns[pidx].len());
    }
    return @max(rows, 1);
}

/// SID-Wizard's own pattern ceiling: the amount is a byte the format
/// caps at $7F (the loader refuses past it, the writer's
/// TooManyPatterns rail agrees). Since IV.2 the TABLE rides a
/// PATTERNS_CAP allocation, so pattern CREATION is a length move — the
/// ORDERS_CAP argument: the player re-reads `module.patterns` on every
/// access and the pointer never moves.
pub const PATTERNS_CAP: usize = 0x7F;

/// The chord table's ceiling: its packed length is a header BYTE, so
/// 255 is the format's own rail. Capacity-backing it (IV.4) is what
/// makes chord edits LIVE — the chips cache the slice, and a pointer
/// that never moves keeps every cached read safe while the bytes
/// change in place.
pub const CHORDS_CAP: usize = 255;

/// The tempo table's backing buffer. SID-Wizard's whole TEMPOTBL area
/// is 128 bytes (`SWM-spec.src:19 TempoTableLen=128`), and the runtime
/// head — the main pair, the per-track pairs and the dummy program 0 —
/// eats `2 + 2*tracks + 1` of it, so the SAVED programs can never
/// legally exceed `tempoBudget()` (119 on a 1SID). The buffer rounds up
/// to 120 so one constant covers every format; the per-format budget is
/// the EDITOR's rail, this is only the allocation.
pub const TEMPO_CAP: usize = 120;

/// How many packed tempo-program bytes a module of `chips` SIDs can
/// carry and still survive SID-Wizard's own round trip: the packer
/// stops at `TempoTableLen - (RESTEMP-TEMPOTBL)` (`packdepack.inc:233`)
/// but the DEPACKER restores one byte fewer (`packdepack.inc:468`,
/// `(TempoTableLen-1)-(RESTEMP-TEMPOTBL)`), so the safe cap is
/// 119/113/107/101 for 1-4 chips = `125 - 6*chips`.
pub fn tempoBudget(chips: usize) usize {
    return 125 - 6 * chips;
}

/// THE W## BANK'S ADDRESS SPACE (M27/VIII.3b). SID-Wizard's instrument
/// cap SHRINKS as chips are added — 36/29/26/22 for 1-4 — because the
/// C64 runs out of memory, not out of numbering, and that number is a
/// property of the FILE (`layout.chips`), fixed for the module's life.
/// So the bank is allocated once at its own cap and every slot in it
/// exists, born `blankInstrument()`: SID-Wizard's default body under an
/// eight-space name, which is m64's own ruling — *"they show a default
/// instrument, obviously without a name, and one can always go to any
/// instrument and just edit it."* `insamo` stays a save-time derivation
/// (`instrumentCount`).
///
/// This is the ONE copy of the number — `swexport.instCap` delegates
/// here, because swexport imports swmod and the address space has to be
/// decidable by the LOADER, which sits below both.
/// The player SID-Maker embeds for a tune's driver byte (header +$13);
/// DUET implements NORMAL — the other rows of `tools/swm-ab.sh` document
/// the gap. Measured off the example tree: normal 0, light 2, extra 3,
/// bare 4, demo 5 (medium = 1 by elimination; no example carries it).
pub fn driverName(driver_type: u8) []const u8 {
    return switch (driver_type) {
        0 => "normal",
        1 => "medium",
        2 => "light",
        3 => "extra",
        4 => "bare",
        5 => "demo",
        else => "unknown",
    };
}

pub fn instBankCap(chips: usize) usize {
    return switch (chips) {
        0, 1 => 36,
        2 => 29,
        3 => 26,
        else => 22,
    };
}

/// The bank's allocation: `instBankCap(chips)` slots — or `n`, when a
/// foreign file declared more than its own chip count allows — all born
/// blank. The ONLY road that may create a heap module's bank;
/// `deinit` frees this whole region.
pub fn allocInstBank(a: std.mem.Allocator, chips: usize, n: usize) ![]swinst.SwInstrument {
    const buf = try a.alloc(swinst.SwInstrument, @max(instBankCap(chips), n));
    @memset(buf, swinst.blankInstrument());
    return buf;
}

/// How many chords a packed table holds — one per `$7E`/`$7F` mark.
pub fn countChords(chords: []const u8) usize {
    var n: usize = 0;
    for (chords) |b| {
        if (b == 0x7E or b == 0x7F) n += 1;
    }
    return n;
}

/// chord number n (1-based) starts after the (n-1)th $7E/$7F — the
/// loader's rule, shared with every edit (setChords recomputes IN
/// PLACE: the chips point at this array, so values update live).
/// Program n starts after the (n-1)th bit7-terminated entry; program
/// numbering matches Big-FX $12/$15 parameters (1-based, slot 0 = start
/// of table). The chord scan's shape one table over: a terminator on
/// the very last byte opens no new base.
pub fn computeTempoBases(table: []const u8, bases: *[64]u8) void {
    bases.* = @splat(0);
    var prog: usize = 0;
    for (table, 0..) |b, k| {
        if (b & 0x80 != 0 and prog + 1 < bases.len and k + 1 < table.len) {
            prog += 1;
            bases[prog] = @intCast(k + 1);
        }
    }
}

/// ... and the pointer BEHIND the last chord too, as SID-Maker writes it
/// (`inx / sta CHDPTRLO+1,x` on every mark, the last one included): chord
/// n+1 of an n-chord table starts where the table ends, at TEMPOTBL, and a
/// tune that names it plays the tempo bytes (SwChip.chordByte). Chord 0 is
/// not in this array: its pointer is the tempo table's (SwChip.chordBase).
pub fn computeChordBases(chords: []const u8, bases: *[MAX_CHORDS]u8) void {
    bases.* = @splat(0);
    var chord: usize = 1;
    for (chords, 0..) |b, k| {
        if ((b == 0x7E or b == 0x7F) and chord + 1 < MAX_CHORDS) {
            chord += 1;
            bases[chord] = @truncate(k + 1);
        }
    }
}

/// The allocation behind every live pattern TABLE (IV.2):
/// `@max(PATTERNS_CAP, n)` slots with the parked tail initialized to
/// the empty pattern, so a partial table frees total ground. This pair
/// is the ONLY one that may create or free a heap module's table (the
/// allocSeq contract, third application) — `deinit` frees the CAPACITY
/// region, so a table built any other way is an invalid free waiting.
pub fn allocPatternTable(a: std.mem.Allocator, n: usize, dpl: u8) ![]Pattern {
    const buf = try a.alloc(Pattern, @max(PATTERNS_CAP, n));
    const armed: u8 = if (dpl == 0) 64 else dpl;
    for (buf) |*p| p.* = .{ .rows_data = emptyRows(armed), .rows = armed };
    // THE SLOT LAW (M27): the table IS the address space. Every one of
    // SID-Wizard's 127 pattern numbers exists from the moment a module
    // does; the ones nobody typed in carry no rows (`Pattern.live`), so
    // the whole reservation is 3 KB rather than 127 x 248 rows.
    return buf[0..@max(PATTERNS_CAP, n)];
}

/// The other half: parked slots (an undone create) own rows too, so
/// the walk covers the whole capacity region.
pub fn freePatternTable(a: std.mem.Allocator, patterns: []Pattern) void {
    const buf = patterns.ptr[0..@max(PATTERNS_CAP, patterns.len)];
    for (buf) |p| {
        freePatternRows(a, p.rows_data);
        if (p.spare) |r| a.free(r[0..ROWS_CAP]);
    }
    a.free(buf);
}

/// The DEPACKED stream length the writer will need for these rows —
/// 1 terminator slot + 1, 2, 3 or 4 bytes per row (emitRow's sizes;
/// an empty row is one byte before RLE, and RLE never grows it).
/// swwriter refuses a pattern past MAX_PATTERN_BYTES = 249, so a
/// resize verb must ask FIRST or it creates a module that cannot save.
pub fn patternStreamLen(rows: []const Row) usize {
    var n: usize = 1; // the terminator slot
    for (rows) |r| {
        n += if (r.ins == 0 and r.fx == 0)
            @as(usize, 1)
        else if (r.fx == 0)
            2
        else if (r.fx < 0x20)
            4
        else
            3;
    }
    return n;
}

/// SID-Wizard's own default base addresses for the 2nd, 3rd and 4th
/// chip, as the `sid_id` bytes SPELL them: the byte is an INDEX that
/// `CalcSIDaddID` resolves (settings.cfg) — 0 is the head of the
/// typical-address word table (`$D420`), and 6/7 fall through its tail
/// arithmetic to `$D440`/`$D460`. Those three are `defaultSID2BASE`,
/// `defaultSID3BASE` and `defaultSID4BASE`, and the real corpus agrees
/// byte for byte (`thizizda.swt` = 0,6 · `4sid-example.swq` = 0,6,7).
///
/// Zeros would have been three chips stacked on ONE address — silent
/// nonsense on real hardware, and invisible here, because DUET maps
/// its chips by INDEX and never reads these bytes back.
pub const SID_ID_DEFAULTS = [MAX_CHIPS - 1]u8{ 0, 6, 7 };

/// The raw header of a fresh n-chip module, corpus-shaped: the magic,
/// fspeed 1, highlight 4, mute/solo all $FF (one byte per channel),
/// default pattern length 64, counts zeroed (the writer patches them),
/// driver 0 (normal), tuning 0 (440 Hz PAL), author spaces, and the
/// chips-1 SID-address selectors above. Bytes past `layout.size` stay
/// zero and are never written.
pub fn headerTemplate(chips: usize) [MAX_HEADER]u8 {
    const l = layoutForChips(chips);
    var h: [MAX_HEADER]u8 = @splat(0);
    @memcpy(h[0..4], l.magic);
    h[l.fspeed] = 1;
    h[l.hili] = 4;
    h[l.defplen] = 64;
    if (l.chips == 1) { // the obsolete pair — 1,1 in every SW 1.97 file
        h[6] = 1;
        h[7] = 1;
    }
    if (l.sid_id) |sid0| // one selector per chip PAST the first
        @memcpy(h[sid0..][0 .. l.chips - 1], SID_ID_DEFAULTS[0 .. l.chips - 1]);
    for (h[l.mute..][0..l.tracks()]) |*b| b.* = 0xFF; // all channels on
    for (h[l.author..][0..40]) |*b| b.* = ' ';
    return h;
}

/// The 1SID template — the default for hand-built modules (the export
/// path and the tests), which are 1SID unless they say otherwise.
pub const HEADER_TEMPLATE: [MAX_HEADER]u8 = headerTemplate(1);

pub const SwModule = struct {
    allocator: std.mem.Allocator,
    header: Header,
    /// Which of the four formats this is — the chip count, the header
    /// geometry and the track count, all in one pointer. Hand-built
    /// modules are 1SID until an exporter says otherwise.
    layout: *const Layout = &LAYOUTS[0],
    /// C64 PRG load address (file bytes 0-1) — varies per file; kept
    /// for byte-identical round trips. $204C = SW 1.97's default.
    load_addr: [2]u8 = .{ 0x4C, 0x20 },
    /// The file's header verbatim (unknown/obsolete offsets preserved);
    /// the writer re-emits `layout.size` of it with counts+typed fields
    /// patched. Hand-built modules start from the template.
    raw_header: [MAX_HEADER]u8 = HEADER_TEMPLATE,
    /// Per-track orderlists: sequences[subtune * tracks() + track].
    sequences: [][]u8,
    patterns: []Pattern, // patterns[0] = pattern number 1
    instruments: []swinst.SwInstrument, // [0] = instrument number 1
    chords: []u8, // packed chord table (0-based copy)
    /// The allocation behind `chords` when it is CAPACITY-BACKED
    /// (IV.4): 0 = an exact allocation (foreign/test builders — the
    /// editor refuses those). The twin-field shape (IT's patterns_buf)
    /// rather than a free-by-convention, because an EMPTY table cannot
    /// carry a convention. Loader and createTemplate always back at
    /// CHORDS_CAP so the pointer never moves under the audio thread.
    chords_cap: usize = 0,
    chord_bases: [MAX_CHORDS]u8, // chord number -> offset into chords
    tempo_table: []u8, // packed tempo programs
    /// The chords_cap twin for the tempo table: how many bytes stand
    /// behind `tempo_table.ptr`. 0 = an exact allocation (hand-built
    /// test modules), which `setTempoTable` refuses to grow — a tempo
    /// table is legally EMPTY (12 of our 15 corpus modules), so a bare
    /// slice cannot carry the convention.
    tempo_cap: usize = 0,
    tempo_prog_bases: [64]u8, // program number -> offset
    subtune_tempos: [][2]u8, // [left, right] per subtune
    /// How many SUBTUNE SLOTS the two tables above were reserved for
    /// (`allocSeqTable`/`allocSubtuneTempos`) — the sequences in groups
    /// of `tracks()`, the funktempos one each. 0 = an exact allocation
    /// (the exporter, the tests), which `addSubtune` refuses to grow:
    /// the `chords_cap` twin-field shape, for the same reason.
    subtune_cap: usize = 0,

    /// SID voices this module drives = 3 per chip. Orderlists come in
    /// groups of this many, one group per subtune.
    pub fn tracks(self: *const SwModule) usize {
        return self.layout.tracks();
    }

    pub fn chips(self: *const SwModule) usize {
        return self.layout.chips;
    }

    pub fn subtuneCount(self: *const SwModule) usize {
        return self.sequences.len / self.tracks();
    }

    /// How many subtunes this module could still grow to — its format's
    /// SID-Wizard cap, or the count it arrived with when a converter
    /// handed us more than that (we never SHRINK somebody's file).
    pub fn subtuneCap(self: *const SwModule) usize {
        return self.subtune_cap;
    }

    /// Slots behind the two subtune tables: the reservation when there
    /// is one, the live length when there is not.
    fn seqSlots(self: *const SwModule) usize {
        return @max(self.subtune_cap * self.tracks(), self.sequences.len);
    }

    // ------------------------------------------------ THE SAVED COUNTS
    //
    // THE SLOT LAW (M27), the SW half. Every slot exists in memory; the
    // header's `insamo` / `patamo` / `chordlen` bytes are a SAVE-TIME
    // derivation — the highest non-blank slot — so a bank of 36
    // addressable instruments still writes the six a tune uses. Only
    // `swwriter` calls these.
    //
    // The one thing the IT side does not need: **a REFERENCE FLOOR.**
    // An SW orderlist byte is a pattern number the C64 player indexes
    // directly, so a pattern that is PLACED must exist even when it is
    // empty, or the player reads past the table. The same argument holds
    // for a chord an instrument names.

    /// Is this pattern slot empty? No storage, or the header's default
    /// length with nothing in any row. A pattern somebody RESIZED is
    /// content even when silent (schism's rule for `pattern_size`).
    pub fn patternIsBlank(self: *const SwModule, idx: usize) bool {
        if (idx >= self.patterns.len) return true;
        const p = &self.patterns[idx];
        if (!p.live()) return true; // the shared silence, by definition
        if (p.rows_data.len == 0) return true;
        if (p.rows_data.len != @as(usize, self.header.default_pattern_len)) return false;
        for (p.rows_data) |r| {
            if (r.note != 0 or r.ins != 0 or r.fx != 0 or r.val != 0) return false;
        }
        return true;
    }

    /// The highest pattern NUMBER (1-based) any orderlist places.
    pub fn highestPlacedPattern(self: *const SwModule) usize {
        var hi: usize = 0;
        for (self.sequences) |seq| {
            var it = SeqIter{ .seq = seq };
            while (it.next()) |s| switch (s.entry) {
                .pattern => |p| hi = @max(hi, @as(usize, p)),
                // `$00` places NOTHING (s73): it is the empty slot, not
                // phrase 1 — the player floors it at 1 to have something
                // to read, which is not the same as the tune using it
                else => {},
            };
        }
        return hi;
    }

    /// `patamo`: the highest non-blank pattern, floored by the highest
    /// one any orderlist places, floored at 1 (a module always has one).
    pub fn patternCount(self: *const SwModule) usize {
        var n = self.patterns.len;
        while (n > 1 and self.patternIsBlank(n - 1)) n -= 1;
        return @max(n, @max(self.highestPlacedPattern(), 1));
    }

    /// `insamo`: the highest non-blank instrument. Floored at 1 — every
    /// SW file in the 1.97 examples carries at least one (IV.1's rule,
    /// read from the other side).
    pub fn instrumentCount(self: *const SwModule) usize {
        var n = self.instruments.len;
        while (n > 1 and self.instruments[n - 1].isBlank()) n -= 1;
        return @min(n, self.instruments.len);
    }

    /// The highest chord NUMBER (1-based) any instrument names in its
    /// default-chord byte — the chord table's reference floor.
    ///
    /// A BLANK slot names nothing (VIII.3b): its default-chord byte is
    /// `$01` because that is what SID-Wizard's default body carries,
    /// not because anybody chose it — and with the bank preallocated
    /// that prefill would otherwise floor every module's `chordlen` at
    /// one chord. Same argument as `amber.it`'s liner notes, read from
    /// the other side: a name is a decision, a prefill is not.
    pub fn highestNamedChord(self: *const SwModule) usize {
        var hi: usize = 0;
        for (self.instruments) |*ins| {
            if (ins.isBlank()) continue;
            const c = ins.data[swinst.OFF_DEF_CHORD];
            if (c != 0 and c < MAX_CHORDS) hi = @max(hi, c);
        }
        return hi;
    }

    /// `chordlen`: the packed table with its trailing EMPTY chords cut.
    /// An untouched chord slot is a lone `$7E` (RETURN with no notes),
    /// which is what M27's prefill writes and what nobody needs saved —
    /// but only past the last chord an instrument NAMES, because a named
    /// empty chord that vanished would re-resolve to chord 1.
    pub fn chordsSavedLen(self: *const SwModule) usize {
        const floor = self.highestNamedChord();
        var n = self.chords.len;
        var chords_left = countChords(self.chords);
        while (n >= 1 and chords_left > floor) : (chords_left -= 1) {
            if (self.chords[n - 1] != 0x7E) break;
            if (n >= 2 and self.chords[n - 2] != 0x7E and self.chords[n - 2] != 0x7F) break;
            n -= 1;
        }
        return n;
    }


    /// Publish an edited sequence under a (possibly running) transport.
    /// Grow writes the payload first and the length last; shrink does
    /// the reverse — the audio thread bounds-checks every read, so the
    /// one state it must never see is a length that promises bytes
    /// nothing wrote. Refuses sequences the allocSeq contract cannot
    /// vouch for (empty, or longer than SEQ_CAP — a foreign oversize
    /// stays read-only).
    pub fn setSeq(self: *SwModule, idx: usize, bytes: []const u8) bool {
        if (idx >= self.sequences.len) return false;
        const s = self.sequences[idx];
        if (s.len == 0 or s.len > SEQ_CAP) return false;
        if (bytes.len == 0 or bytes.len > SEQ_CAP) return false;
        const buf = s.ptr[0..SEQ_CAP];
        if (bytes.len >= s.len) {
            @memcpy(buf[0..bytes.len], bytes);
            self.sequences[idx] = buf[0..bytes.len];
        } else {
            self.sequences[idx] = buf[0..bytes.len];
            @memcpy(buf[0..bytes.len], bytes);
        }
        return true;
    }

    /// **CREATE A SUBTUNE** — one more set of orderlists, with a
    /// funktempo pair of its own. Returns its 0-based number, or null
    /// when the reservation is full (which IS the format's cap: see
    /// `Layout.maxSubtunes`).
    ///
    /// SID-Wizard has no such verb, because it never needs one — every
    /// subtune slot exists from load and the editor only SELECTS
    /// (`keyhandler.inc`'s `incSubt`: *"increment subtune / cmp
    /// #maxsubtuneamount"* and nothing else). DUET reserves the same
    /// slots and keeps a LIVE LENGTH in front of them, so creating one
    /// is that length moving by a group: **no allocation, no pointer
    /// move**, and safe under a playing transport — the orderlists and
    /// the tempo pair are written BEFORE the count that reaches them
    /// (setSeq's torn-read discipline, one level up; `swplayer` reads
    /// `subtuneCount()` off `sequences.len` and indexes
    /// `subtune_tempos` behind it).
    ///
    /// **What it is born as:** one phrase per track, then the END —
    /// SID-Wizard's own new tune (`menu.inc`'s `CINITUN`: *"create a
    /// default subtune with pattern 1..3"*, which is what
    /// `createTemplate` opens on). The numbers 01 02 03 belong to
    /// subtune 1 though, so this reaches for phrases nothing PLACES and
    /// nobody has typed in — `N`'s rule ("the lowest phrase number this
    /// subtune does not place") asked of the whole module. With none
    /// left it falls back to SID-Wizard's own empty orderlist, the lone
    /// `$FE`, which the editor grows from the first digit.
    pub fn addSubtune(self: *SwModule) ?usize {
        const subs = self.subtuneCount();
        if (self.subtune_cap == 0 or subs >= self.subtune_cap) return null;
        const trk = self.tracks();
        const seq_buf = self.sequences.ptr[0 .. self.subtune_cap * trk];
        const tem_buf = self.subtune_tempos.ptr[0..self.subtune_cap];

        // WHICH PHRASE NUMBERS ARE SPOKEN FOR: placed by any orderlist
        // of any subtune, or typed in (a phrase nobody places can still
        // hold work — that is the save report's whole subject).
        var taken: [PATTERNS_CAP + 1]bool = @splat(true); // 0 is not a phrase
        var n: usize = 1;
        while (n <= self.patterns.len and n <= PATTERNS_CAP) : (n += 1)
            taken[n] = !self.patternIsBlank(n - 1);
        for (self.sequences) |seq| {
            var it = SeqIter{ .seq = seq };
            while (it.next()) |s| switch (s.entry) {
                .pattern => |p| if (p >= 1 and p <= PATTERNS_CAP) {
                    taken[p] = true;
                },
                else => {},
            };
        }

        var free_n: usize = 1;
        for (0..trk) |t| {
            const slot = &seq_buf[subs * trk + t];
            if (slot.len == 0 or slot.len > SEQ_CAP) return null; // not ours to write
            while (free_n <= PATTERNS_CAP and taken[free_n]) free_n += 1;
            var born: [2]u8 = .{ 0, 0xFE };
            var bytes: []const u8 = PARKED_SEQ[0..];
            if (free_n <= PATTERNS_CAP) {
                taken[free_n] = true;
                born[0] = @intCast(free_n);
                bytes = born[0..];
            }
            const buf = slot.ptr[0..SEQ_CAP];
            @memcpy(buf[0..bytes.len], bytes);
            slot.* = buf[0..bytes.len];
        }
        tem_buf[subs] = DEF_SUBTEMPO;
        self.subtune_tempos = tem_buf[0 .. subs + 1];
        self.sequences = seq_buf[0 .. (subs + 1) * trk]; // published LAST
        return subs;
    }

    /// Resize a pattern LIVE (II.2) — the column IS the pattern, so
    /// this is the SW face of the `l` popup. Length-only over the
    /// capacity backing: grow writes empty payload rows first and the
    /// length last, shrink moves the length first (setSeq's torn-read
    /// discipline — the player bounds-checks every rowAt). Refuses
    /// what allocPatternRows cannot vouch for (empty, or a foreign
    /// oversize pattern, which stays read-only).
    pub fn setPatternLen(self: *SwModule, idx: usize, new_rows: usize) bool {
        if (idx >= self.patterns.len) return false;
        // M27: choosing a length IS content, so it pays for the slot —
        // and the shared-silence block is read-only besides.
        if (!self.materializePattern(idx)) return false;
        const p = &self.patterns[idx];
        if (p.rows_data.len == 0 or p.rows_data.len > ROWS_CAP) return false;
        if (new_rows == 0 or new_rows > ROWS_CAP) return false;
        const buf = p.rows_data.ptr[0..ROWS_CAP];
        if (new_rows > p.rows_data.len) {
            @memset(buf[p.rows_data.len..new_rows], .{});
            p.rows_data = buf[0..new_rows];
        } else {
            p.rows_data = buf[0..new_rows];
        }
        p.rows = @intCast(new_rows);
        return true;
    }

    /// Publish whole pattern CONTENT + length (the undo road: a shrink
    /// drops rows, so its record carries them and this brings them
    /// back). Same contract and ordering as setPatternLen.
    pub fn setPatternRows(self: *SwModule, idx: usize, rows: []const Row) bool {
        if (idx >= self.patterns.len) return false;
        if (!self.materializePattern(idx)) return false; // M27, as setPatternLen
        const p = &self.patterns[idx];
        if (p.rows_data.len == 0 or p.rows_data.len > ROWS_CAP) return false;
        if (rows.len == 0 or rows.len > ROWS_CAP) return false;
        const buf = p.rows_data.ptr[0..ROWS_CAP];
        if (rows.len >= p.rows_data.len) {
            @memcpy(buf[0..rows.len], rows);
            p.rows_data = buf[0..rows.len];
        } else {
            p.rows_data = buf[0..rows.len];
            @memcpy(buf[0..rows.len], rows);
        }
        p.rows = @intCast(rows.len);
        return true;
    }

    /// Publish an edited chord table (IV.4): value bytes in place, the
    /// length last on grow / first on shrink (setSeq's torn-read
    /// discipline — the chips' cached slice always points at valid
    /// memory because the capacity buffer never moves), then the bases
    /// recomputed IN PLACE. Refuses a table the capacity contract
    /// cannot vouch for, and the format's own 255-byte ceiling.
    pub fn setChords(self: *SwModule, bytes: []const u8) bool {
        if (self.chords_cap == 0) return false;
        if (bytes.len > self.chords_cap) return false;
        const buf = self.chords.ptr[0..self.chords_cap];
        if (bytes.len >= self.chords.len) {
            @memcpy(buf[0..bytes.len], bytes);
            self.chords = buf[0..bytes.len];
        } else {
            self.chords = buf[0..bytes.len];
            @memcpy(buf[0..bytes.len], bytes);
        }
        computeChordBases(self.chords, &self.chord_bases);
        return true;
    }

    /// Publish an edited tempo table (the tempo pane): `setChords`'
    /// exact shape one table over — value bytes in place, the length
    /// last on grow / first on shrink, the program bases recomputed IN
    /// PLACE (the audio thread's `progBase` reads them live; a torn
    /// base is a bounded wrong jump, never an out-of-range one).
    /// Refuses a table the capacity contract cannot vouch for. The
    /// per-format byte budget (`tempoBudget`) is the editor's refusal,
    /// not this one's — a foreign file past it still round-trips.
    pub fn setTempoTable(self: *SwModule, bytes: []const u8) bool {
        if (self.tempo_cap == 0) return false;
        if (bytes.len > self.tempo_cap) return false;
        const buf = self.tempo_table.ptr[0..self.tempo_cap];
        if (bytes.len >= self.tempo_table.len) {
            @memcpy(buf[0..bytes.len], bytes);
            self.tempo_table = buf[0..bytes.len];
        } else {
            self.tempo_table = buf[0..bytes.len];
            @memcpy(buf[0..bytes.len], bytes);
        }
        computeTempoBases(self.tempo_table, &self.tempo_prog_bases);
        return true;
    }

    /// Write a subtune's funktempo pair in place (two u8 stores into
    /// the reservation-backed table — no length moves, so the audio
    /// thread's per-frame read never races a realloc).
    pub fn setSubtuneTempo(self: *SwModule, sub: usize, pair: [2]u8) bool {
        if (sub >= self.subtune_tempos.len) return false;
        self.subtune_tempos[sub] = pair;
        return true;
    }

    /// Pay for a phrase's rows the first time somebody types in it
    /// (M27). Idempotent, and the ONLY road from "addressable" to
    /// "live". LIVE under a running transport: the rows are filled
    /// before `rows_data` grows to reach them, and the capacity-backed
    /// table pointer never moves (the player re-reads `patterns` on
    /// every access and `rowAt` clamps). false = out of range.
    pub fn materializePattern(self: *SwModule, idx: usize) bool {
        if (idx >= self.patterns.len) return false;
        const p = &self.patterns[idx];
        if (p.live()) return true;
        // SAME LENGTH as the block it replaces, so the publish is a
        // pointer swap the audio thread cannot read into trouble.
        const dpl: usize = @min(@max(p.rows_data.len, 1), ROWS_CAP);
        if (p.spare) |r| {
            @memset(r[0..dpl], .{});
            p.rows_data = r[0..dpl];
            p.spare = null;
        } else p.rows_data = allocPatternRows(self.allocator, emptyRows(dpl)) catch return false;
        p.rows = @intCast(dpl);
        return true;
    }

    /// ... and BACK: nobody has typed in this phrase, and it is `rows` long, as
    /// it was then. The file does not count it any more. LIVE like the way in:
    /// its own rows go blank at that length first, and then the shared silence
    /// takes their place, a pointer swap at one length. false = out of range,
    /// or a foreign oversize phrase, which stays as it is.
    pub fn releasePattern(self: *SwModule, idx: usize, rows: usize) bool {
        if (idx >= self.patterns.len or rows == 0 or rows > ROWS_CAP) return false;
        const p = &self.patterns[idx];
        if (p.live()) {
            if (!self.setPatternRows(idx, emptyRows(rows))) return false;
            p.spare = p.rows_data.ptr;
        }
        p.rows_data = emptyRows(rows);
        p.rows = @intCast(rows);
        return true;
    }

    /// Where an add LANDS in the bank: the FIRST BLANK slot, never
    /// "the end" (VIII.3b — `firstBlankSample`'s rule, SW side). Clear
    /// W02 and load a `.swi` and it goes back into W02, leaving W03
    /// alone. Null = the whole address space holds something, and that
    /// is SID-Wizard's own cap, not a number of ours.
    pub fn addInstrument(self: *SwModule, inst: swinst.SwInstrument) ?usize {
        const i = self.firstBlankInstrument() orelse return null;
        self.instruments[i] = inst;
        return i;
    }

    /// ... and the question on its own, for a caller that must REFUSE
    /// before it stops the device (the decide-then-move rule).
    pub fn firstBlankInstrument(self: *const SwModule) ?usize {
        for (self.instruments, 0..) |*slot, i| {
            if (slot.isBlank()) return i;
        }
        return null;
    }

    pub fn deinit(self: *SwModule) void {
        const a = self.allocator;
        freeSeqTable(a, self.sequences, self.seqSlots());
        freePatternTable(a, self.patterns);
        a.free(self.instruments);
        if (self.chords_cap > 0)
            a.free(self.chords.ptr[0..self.chords_cap])
        else
            a.free(self.chords);
        if (self.tempo_cap > 0)
            a.free(self.tempo_table.ptr[0..self.tempo_cap])
        else
            a.free(self.tempo_table);
        a.free(self.subtune_tempos.ptr[0..@max(self.subtune_cap, self.subtune_tempos.len)]);
        a.destroy(self);
    }
};

/// A session-born module (IV.3, NEW SWM…) — **the way SID-Wizard
/// opens** (M27 ruling 3, VIII.4, m64 verified against the real
/// program): the header template, the ONE-ROW orderlist `01 02 03`
/// (each voice on a phrase of its own, then `$FF $00` — SW's own loop
/// tail), all three phrases EMPTY at the default 64 rows, a single
/// funktempo pair at the classic 6, and every instrument slot blank
/// (SID-Wizard's default body, unnamed; W01 had a name until s181).
///
/// `chips` picks WHICH of the four formats is born (s59): a 2SID tune
/// is the same tune with six tracks on phrases `01..06`, a 3SID nine,
/// a 4SID twelve — one phrase per voice, so the first thing you type
/// still lands somewhere only that voice owns. The chip count is the
/// only input, because in SW it decides everything else: the magic,
/// the header geometry, the track count and the instrument cap all
/// hang off `layoutForChips`.
///
/// Nothing here is materialized: the phrases are the shared silence,
/// and they reach the file anyway because a PLACED pattern is a
/// reference floor under `patternCount` (an SW orderlist byte is an
/// index the C64 walks). Every part speaks the capacity contracts, so
/// the editor can grow it live from the first key; the writer
/// round-trips it byte-identically (pinned).
pub fn createTemplate(gpa: std.mem.Allocator, chips: usize) !*SwModule {
    const layout = layoutForChips(chips);
    const mod = try gpa.create(SwModule);
    errdefer gpa.destroy(mod);
    mod.* = .{
        .allocator = gpa,
        .layout = layout,
        .raw_header = headerTemplate(layout.chips),
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 64,
            .driver_type = 0, // normal — the driver we implement
            .tuning_type = 0, // 440 Hz PAL
            .author = @splat(' '),
        },
        .sequences = &.{},
        .patterns = &.{},
        .instruments = &.{},
        .chords = &.{},
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &.{},
        // room for every subtune SID-Wizard would give this format, so
        // the SWM song face's [+ SUBTUNE] never has to allocate
        .subtune_cap = layout.maxSubtunes(),
    };
    errdefer {
        if (mod.sequences.len > 0)
            freeSeqTable(gpa, mod.sequences, mod.subtune_cap * layout.tracks());
        if (mod.patterns.len > 0) freePatternTable(gpa, mod.patterns);
        if (mod.instruments.len > 0) gpa.free(mod.instruments);
        if (mod.chords_cap > 0)
            gpa.free(mod.chords.ptr[0..mod.chords_cap])
        else if (mod.chords.len > 0) gpa.free(mod.chords);
        if (mod.tempo_cap > 0)
            gpa.free(mod.tempo_table.ptr[0..mod.tempo_cap])
        else if (mod.tempo_table.len > 0) gpa.free(mod.tempo_table);
        if (mod.subtune_tempos.len > 0)
            gpa.free(mod.subtune_tempos.ptr[0..mod.subtune_cap]);
    }
    const tracks = layout.tracks();
    mod.patterns = try allocPatternTable(gpa, tracks, 64);

    const seqs = try allocSeqTable(gpa, tracks, tracks, mod.subtune_cap);
    mod.sequences = seqs;
    // ONE ROW, ONE PHRASE PER VOICE: voice n opens on phrase n, so the
    // very first thing you type goes somewhere that is only that
    // voice's — three phrases on a `.swm`, twelve on a `.swq`.
    //
    // ... AND A ROW 001 THAT SAYS **END** (m64, s72: *"the orderlist
    // must open not only with order 00: 01, 02, 03 — but also an END on
    // each channel in order 01"*). Every SID-Wizard orderlist ends in an
    // END or a JUMP; opening on the END shows a first-time user the law
    // instead of hiding it inside a `$FF 00` loop, and ENTER on that row
    // turns it into the loop the moment the tune wants one.
    for (seqs, 0..) |*s, v|
        s.* = try allocSeq(gpa, &[_]u8{ @intCast(v + 1), 0xFE });

    mod.instruments = try allocInstBank(gpa, layout.chips, 1);
    // EVERY SLOT IS BLANK, W01 too (m64, s181): the first instrument
    // that comes in takes W01, so a remix keeps its source's numbers. A
    // blank slot still sounds (SID-Wizard's default body), and
    // `instrumentCount`'s floor saves W01 as that body, unnamed.

    const cbuf = try gpa.alloc(u8, CHORDS_CAP);
    mod.chords = cbuf[0..0];
    mod.chords_cap = cbuf.len;
    const tbuf = try gpa.alloc(u8, TEMPO_CAP);
    mod.tempo_table = tbuf[0..0];
    mod.tempo_cap = tbuf.len;
    // SID-Wizard's exact defsubtempo pair — tempo 6, with 3 PARKED
    // BIT7-SET in the second slot. The bit matters beyond fidelity:
    // if the pair is ever toggled to funktempo (our ENTER, SW's C=+T
    // just flips bit7 on the LEFT byte), the right byte must still
    // terminate the two-entry program or SW's player walks off the
    // pair into the track slots. (s80; the pre-s80 template parked a
    // plain 6 there.)
    const tempos = try allocSubtuneTempos(gpa, 1, mod.subtune_cap);
    tempos[0] = DEF_SUBTEMPO;
    mod.subtune_tempos = tempos;
    return mod;
}

pub const LoadError = error{
    TooShort,
    BadMagic,
    BadCounts,
    Truncated,
    BadInstrument,
    OutOfMemory,
};

/// Backwards cursor over the module bytes (mirrors DataIndex--).
const Cursor = struct {
    data: []const u8,
    pos: usize, // index of the NEXT byte to read (reading moves down)

    fn take(self: *Cursor) LoadError!u8 {
        if (self.pos == 0) return LoadError.Truncated;
        self.pos -= 1;
        return self.data[self.pos];
    }
    /// Take n bytes ENDING at the cursor, preserving file order.
    fn takeSlice(self: *Cursor, n: usize) LoadError![]const u8 {
        if (self.pos < n) return LoadError.Truncated;
        self.pos -= n;
        return self.data[self.pos .. self.pos + n];
    }
};

pub fn load(allocator: std.mem.Allocator, bytes: []const u8) LoadError!*SwModule {
    if (bytes.len < 2 + 4) return LoadError.TooShort;
    const m = bytes[2..]; // skip C64 load address
    const lay = layoutFor(m[0..4]) orelse return LoadError.BadMagic;
    if (bytes.len < 2 + @as(usize, lay.size) + 4) return LoadError.TooShort;
    const tracks = lay.tracks();

    const seq_amount: usize = m[lay.seqamo];
    const pat_amount: usize = m[lay.patamo];
    const ins_amount: usize = m[lay.insamo];
    const chord_len: usize = m[lay.chordlen];
    const tempo_len: usize = m[lay.tempolen];
    const subtunes: usize = if (seq_amount != 0) (seq_amount - 1) / tracks + 1 else 1;
    if (seq_amount == 0 or seq_amount % tracks != 0 or subtunes > MAX_SUBTUNES)
        return LoadError.BadCounts;
    if (pat_amount == 0 or pat_amount > 0x7F) return LoadError.BadCounts;

    const mod = try allocator.create(SwModule);
    errdefer allocator.destroy(mod);
    var raw_hdr: [MAX_HEADER]u8 = @splat(0);
    @memcpy(raw_hdr[0..lay.size], m[0..lay.size]);
    mod.* = .{
        .allocator = allocator,
        .layout = lay,
        .load_addr = .{ bytes[0], bytes[1] },
        .raw_header = raw_hdr,
        .header = .{
            .fspeed = @max(m[lay.fspeed], 1),
            .highlight = m[lay.hili],
            .default_pattern_len = m[lay.defplen],
            .driver_type = m[lay.driver],
            .tuning_type = m[lay.tuning],
            .author = m[lay.author..][0..40].*,
        },
        .sequences = &.{},
        .patterns = &.{},
        .instruments = &.{},
        .chords = &.{},
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &.{},
        // ROOM TO GROW: the format's own cap — or the count the file
        // arrived with, when a converter wrote past it. We never shrink
        // somebody's file, and `addSubtune` then simply has nowhere to
        // go, which is the same answer SID-Wizard's `incSubt` gives.
        .subtune_cap = @min(@max(lay.maxSubtunes(), subtunes), MAX_SUBTUNES),
    };
    // (errdefer of individual arrays handled by deinit-on-error below)
    errdefer {
        const a = allocator;
        if (mod.sequences.len > 0)
            freeSeqTable(a, mod.sequences, mod.subtune_cap * tracks);
        if (mod.patterns.len > 0) freePatternTable(a, mod.patterns);
        if (mod.instruments.len > 0) a.free(mod.instruments);
        if (mod.chords_cap > 0)
            a.free(mod.chords.ptr[0..mod.chords_cap])
        else if (mod.chords.len > 0) a.free(mod.chords);
        if (mod.tempo_cap > 0)
            a.free(mod.tempo_table.ptr[0..mod.tempo_cap])
        else if (mod.tempo_table.len > 0) a.free(mod.tempo_table);
        if (mod.subtune_tempos.len > 0)
            a.free(mod.subtune_tempos.ptr[0..mod.subtune_cap]);
    }

    var cur = Cursor{ .data = m, .pos = m.len };

    // A. subtune funktempos (2 per subtune, last subtune at EOF)
    {
        const tempos = try allocSubtuneTempos(allocator, subtunes, mod.subtune_cap);
        mod.subtune_tempos = tempos;
        var i: usize = subtunes;
        while (i > 0) {
            i -= 1;
            tempos[i][1] = try cur.take();
            tempos[i][0] = try cur.take();
        }
    }

    // B. tempo table (packed tempo programs) — capacity-backed like
    // the chords one section over, so the tempo pane can move its
    // length live; a foreign table longer than TEMPO_CAP still loads
    // whole (we never shrink somebody's file)
    {
        const raw = try cur.takeSlice(tempo_len);
        const tbuf = try allocator.alloc(u8, @max(TEMPO_CAP, raw.len));
        @memcpy(tbuf[0..raw.len], raw);
        mod.tempo_table = tbuf[0..raw.len];
        mod.tempo_cap = tbuf.len;
        computeTempoBases(mod.tempo_table, &mod.tempo_prog_bases);
    }

    // C. chord table — capacity-backed (IV.4), so the editor can move
    // its length live; a chord_len byte can never exceed CHORDS_CAP
    {
        const raw = try cur.takeSlice(chord_len);
        const cbuf = try allocator.alloc(u8, @max(CHORDS_CAP, raw.len));
        @memcpy(cbuf[0..raw.len], raw);
        mod.chords = cbuf[0..raw.len];
        mod.chords_cap = cbuf.len;
        computeChordBases(mod.chords, &mod.chord_bases);
    }

    // D. instruments (backwards; each = body incl. size byte + 8-char name).
    // The file's `insamo` fills the HEAD of the bank's address space
    // (M27): every slot up to this rig's cap exists from load, born
    // blank, so `+`-ing to W20 in a six-instrument tune lands on a
    // slot that was always there — SID-Wizard's own behaviour.
    {
        const insts = try allocInstBank(allocator, mod.layout.chips, ins_amount);
        mod.instruments = insts;
        var i: usize = ins_amount;
        while (i > 0) {
            i -= 1;
            const name_s = try cur.takeSlice(swinst.NAME_LEN);
            if (cur.pos == 0) return LoadError.Truncated;
            const size = m[cur.pos - 1]; // size byte sits before the name
            if (size < swinst.WF_TABLE + 2 or size >= swinst.MAX_SIZE)
                return LoadError.BadInstrument;
            const body = try cur.takeSlice(@as(usize, size) + 1);
            const name: *const [swinst.NAME_LEN]u8 = @ptrCast(name_s.ptr);
            insts[i] = swinst.parseBody(body, name) catch
                return LoadError.BadInstrument;
        }
    }

    // E. patterns (backwards: row-count byte, then the UNPACKED-size byte,
    // then packed data). The size byte is the DEPACKED length incl. the
    // terminator slot: packed-NOP bytes $70-$77 (only when the preceding
    // file byte is $00 or another packed NOP) expand to (v-$6F) empty
    // rows, so the file block is shorter than `size`. Mirror of
    // SWMconvert.c ProcessSWMver1's expansion loop — the expanded byte
    // stream is then decoded into fixed Rows and dropped.
    {
        const pats = try allocPatternTable(allocator, pat_amount, mod.header.default_pattern_len);
        mod.patterns = pats;
        var i: usize = pat_amount;
        while (i > 0) {
            i -= 1;
            const rows = try cur.take();
            const size = try cur.take();
            if (size < 1) return LoadError.Truncated;
            const data = try allocator.alloc(u8, size);
            defer allocator.free(data);
            data[size - 1] = 0xFF; // terminator (size byte replaced it)
            var j: isize = @as(isize, size) - 2;
            while (j >= 0) {
                const b = try cur.take();
                const prev: u8 = if (cur.pos > 0) m[cur.pos - 1] else 0xFF;
                const b_packed = b >= 0x70 and b <= 0x77;
                const prev_nopish = prev == 0 or (prev >= 0x70 and prev <= 0x77);
                if (b_packed and prev_nopish) {
                    // C quirk: the expansion loop writes k = v-$70+1 zeros
                    // AND the outer for's j-- skips one more (pre-zeroed)
                    // slot — a $7X byte occupies v-$70+2 empty rows.
                    var k: usize = @as(usize, b) - 0x70 + 2;
                    while (k > 0 and j >= 0) : (k -= 1) {
                        data[@intCast(j)] = 0;
                        j -= 1;
                    }
                } else {
                    data[@intCast(j)] = b;
                    j -= 1;
                }
            }
            var rl: std.ArrayList(Row) = .{};
            defer rl.deinit(allocator);
            var it = RowIter{ .data = data };
            while (it.next()) |r| try rl.append(allocator, r);
            // capacity-backed (allocPatternRows), so the editor can
            // move the LENGTH live — the II.2 phrase-length verb
            pats[i] = .{ .rows_data = try allocPatternRows(allocator, rl.items), .rows = rows };
        }
    }

    // F. sequences (backwards: size byte, then size bytes)
    {
        const seqs = try allocSeqTable(allocator, seq_amount, tracks, mod.subtune_cap);
        mod.sequences = seqs;
        var i: usize = seq_amount;
        while (i > 0) {
            i -= 1;
            const size = try cur.take();
            const raw = try cur.takeSlice(size);
            seqs[i] = try allocSeq(allocator, raw);
        }
    }

    // The cursor should now sit exactly at the end of the header — the
    // whole-file check that every count was read from the right offset
    // (it holds for all 143 SW 1.97 modules, all four formats).
    if (cur.pos < lay.size) return LoadError.Truncated; // tolerate padding
    return mod;
}

/// One pattern row — the in-memory truth the transport, the grid and
/// the editor all share. Fixed 4 bytes, so a live edit is a couple of
/// plain byte stores (support bytes first, note last — the IT cells'
/// torn-read discipline).
pub const Row = struct {
    note: u8 = 0, // 0 empty · 1-$5F note · $60+ note-FX
    ins: u8 = 0, // 0 none · 1-$3E instrument · $3F legato · $40+ small-FX
    fx: u8 = 0, // 0 none · <$20 big-FX · else small-FX
    val: u8 = 0, // big-FX parameter
};

/// A row's bytes in the packed stream, the terminator and the packed rests
/// aside — `swwriter.emitRow`'s encoding, for the player's byte position.
pub fn rowBytes(r: Row) struct { b: [4]u8, n: u8 } {
    if (r.ins == 0 and r.fx == 0) return .{ .b = .{ r.note, 0, 0, 0 }, .n = 1 };
    if (r.fx == 0) return .{ .b = .{ r.note | 0x80, r.ins, 0, 0 }, .n = 2 };
    return .{
        .b = .{ r.note | 0x80, r.ins | 0x80, r.fx, r.val },
        .n = if (r.fx < 0x20) 4 else 3,
    };
}

pub fn rowIsRest(r: Row) bool {
    return r.note == 0 and r.ins == 0 and r.fx == 0;
}

/// The rows [start, end) that rest `i` shares ONE byte of the stream with.
/// A lone $00 is itself; a packed rest ($70-$77) is 2..9 rows. The packing
/// is SID-Wizard's (swwriter's comment): a run leads with a literal $00
/// unless the byte before it is $00 already.
pub fn restSpan(rows: []const Row, i: u8) [2]u8 {
    var s: usize = i;
    while (s > 0 and rowIsRest(rows[s - 1])) s -= 1;
    if (s == 0) {
        s = 1; // a pattern never starts on a packed rest
    } else {
        const e = rowBytes(rows[s - 1]);
        if (e.b[e.n - 1] != 0) s += 1;
    }
    if (i < s) return .{ i, i +| 1 }; // the literal
    const start = s + (i - s) / 9 * 9;
    var end: usize = i;
    while (end < rows.len and end < start + 9 and rowIsRest(rows[end])) end += 1;
    return .{ @intCast(start), @intCast(@min(end, 255)) }; // a run's odd one out: a literal too
}

/// The row a tick 0 plays when the last one played rest `i` and no tick 1
/// stepped on. A lone $00 is read again. A packed rest counts down on every
/// tick 0, so the row does advance, through the packed run and round again.
pub fn restAgain(rows: []const Row, i: u8) u8 {
    const span = restSpan(rows, i);
    return if (i + 1 < span[1]) i + 1 else span[0];
}

/// Decoder for the file's variable-length row stream (after packed-NOP
/// expansion) — the loader's half of the encoding swwriter.zig emits.
pub const RowIter = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn next(self: *RowIter) ?Row {
        if (self.pos >= self.data.len) return null;
        const b = self.data[self.pos];
        if (b == 0xFF) return null; // pattern end
        var row = Row{};
        self.pos += 1;
        if (b & 0x80 == 0) {
            row.note = b;
            return row;
        }
        row.note = b & 0x7F;
        if (self.pos >= self.data.len) return row;
        const b2 = self.data[self.pos];
        self.pos += 1;
        if (b2 & 0x80 == 0) {
            row.ins = b2;
            return row;
        }
        row.ins = b2 & 0x7F;
        if (self.pos >= self.data.len) return row;
        row.fx = self.data[self.pos];
        self.pos += 1;
        if (row.fx & 0xE0 == 0 and self.pos < self.data.len) {
            row.val = self.data[self.pos];
            self.pos += 1;
        }
        return row;
    }
};

// ------------------------------------------------------- the orderlist
//
// A sequence is a BYTE STREAM, not a list of pattern numbers, and `$FF`
// takes an operand — so the thing a user sees as one line is an ENTRY of
// one or two bytes. Two consequences the editor lives with:
//
//   1. Position on screen (the entry index) is NOT the stored index
//      (the byte offset). `$FF xx` jumps to a BYTE OFFSET — swplayer's
//      `advanceSequence` does `y = target` — so every insert or delete
//      before a jump must relocate its operand. Displaying the operand
//      as a ROW NUMBER in and out is the same convention the SWI editor
//      already uses for `$FE` jump targets.
//   2. Anything that is not a pattern number is a seq-FX riding IN the
//      list, so an edit that only meant to change a pattern number must
//      leave transposes, volumes, tempos and separators exactly where
//      they were. That is what keeps 142/143 modules byte-identical.
//
// The editing half (I.1b) lives here because both halves are format
// knowledge: `seqReplace` is the ONE structural op (insert = replace
// nothing, delete = replace with nothing) and it relocates every jump
// operand in the same pass — the rule is "a jump keeps pointing at the
// entry it pointed at". `setSeq` publishes the result under a running
// transport with the ORDERS_CAP ordering (grow: payload first, length
// last; shrink: length first), which works because `allocSeq` backs
// every sequence with SEQ_CAP bytes and only the length ever moves.

/// The allocation behind every live sequence: `@max(SEQ_CAP, src.len)`
/// bytes, so the length can move without the pointer ever moving. A
/// zero-length source stays the empty slice (nothing to edit, nothing
/// to free) — degenerate files keep their old read-only behaviour.
pub fn allocSeq(a: std.mem.Allocator, src: []const u8) ![]u8 {
    if (src.len == 0) return &.{};
    const buf = try a.alloc(u8, @max(SEQ_CAP, src.len));
    @memcpy(buf[0..src.len], src);
    return buf[0..src.len];
}

/// The other half of the allocSeq contract. The allocation size is
/// derivable because edits never grow a sequence past SEQ_MAX < SEQ_CAP
/// (`setSeq` refuses), so a sequence longer than SEQ_CAP still has its
/// original length and a shorter one sits in a SEQ_CAP buffer.
pub fn freeSeq(a: std.mem.Allocator, s: []u8) void {
    if (s.len == 0) return;
    a.free(s.ptr[0..@max(SEQ_CAP, s.len)]);
}

/// **THE UNUSED SUBTUNE, SID-WIZARD'S OWN.** Its depacker fills every
/// sequence past the file's count with exactly this
/// (`packdepack.inc`: *"clear unused sequence area"* / *"hardwired
/// delimiter to 1st position of unused sequence"*) — an orderlist that
/// is nothing but its END. So in SID-Wizard all `maxsubtuneamount`
/// subtunes exist from the moment a tune is loaded and `selsubt` only
/// ever SELECTS one; what its packer saves is the sequences up to the
/// last NON-EMPTY one. DUET's table is that same reservation with a
/// live LENGTH in front of it (`subtune_cap`), which is what makes
/// `addSubtune` a length move instead of an allocation.
pub const PARKED_SEQ = [_]u8{0xFE};

/// `defsubtempo1`/`defsubtempo2` — the funktempo pair SID-Wizard hands
/// a subtune nobody has set (`settings.cfg:305-306`, used for workfile
/// initialization). Bit 7 on the left byte means SINGLE tempo, so this
/// reads "tempo 6", with 3 parked in the second slot for the day
/// somebody toggles funktempo on.
pub const DEF_SUBTEMPO = [2]u8{ 0x86, 0x83 };

/// The allocation behind a module's sequence TABLE: `n` LIVE orderlists
/// over a reservation of `subtune_cap` groups, the parked tail born as
/// `PARKED_SEQ`. The live slots come back empty for the caller to fill
/// (the loader reads them out of the file, `createTemplate` writes the
/// opening row) — every one of them still has to go through `allocSeq`.
///
/// This pair is the ONLY one that may create or free a module's table
/// (the allocPatternTable contract, orderlist-shaped): `deinit` frees
/// the CAPACITY region, so a table built any other way is an invalid
/// free waiting. A module that never went through here keeps
/// `subtune_cap = 0` and is exact — the exporter's and the tests'
/// hand-built tables, which cannot grow and do not need to.
pub fn allocSeqTable(
    a: std.mem.Allocator,
    n: usize,
    tracks_n: usize,
    subtune_cap: usize,
) ![][]u8 {
    const buf = try a.alloc([]u8, @max(subtune_cap * tracks_n, n));
    for (buf) |*s| s.* = &.{};
    errdefer {
        for (buf) |s| freeSeq(a, s);
        a.free(buf);
    }
    for (buf[@min(n, buf.len)..]) |*s| s.* = try allocSeq(a, &PARKED_SEQ);
    return buf[0..n];
}

/// The other half: the parked tail owns sequences too, so the walk
/// covers the whole capacity region (freePatternTable's shape).
pub fn freeSeqTable(a: std.mem.Allocator, sequences: [][]u8, slots: usize) void {
    if (sequences.len == 0 and slots == 0) return;
    const buf = sequences.ptr[0..@max(slots, sequences.len)];
    for (buf) |s| freeSeq(a, s);
    a.free(buf);
}

/// The subtune funktempo table, same reservation as the sequences: one
/// pair per subtune slot, the parked ones at SID-Wizard's default.
pub fn allocSubtuneTempos(a: std.mem.Allocator, n: usize, subtune_cap: usize) ![][2]u8 {
    const buf = try a.alloc([2]u8, @max(subtune_cap, n));
    for (buf) |*p| p.* = DEF_SUBTEMPO;
    return buf[0..n];
}

pub const SeqEntry = union(enum) {
    /// `$00` — **NOT a phrase number** (s73). SID-Wizard's own displayer
    /// says so in one line: *"if zero, display dots - zero has special
    /// meaning now, not used as pattern"* (`displayer2.inc`), and its
    /// value writer refuses to make one: *"don't let pattern number to
    /// be $00 (it's special value)"* — typing 0 writes 1. It is the
    /// EMPTY slot, and DUET draws it as dots like SW does. The player
    /// still plays it as pattern 1, which is what the C64 does with it.
    empty,
    pattern: u8, // $01..$7F
    transpose: i8, // $80..$9F, $90 = original
    volume: u8, // $A0..$AF, 0..15
    tempo: u8, // $B0..$EF, 0..63 ($B0 = sentinel no-op)
    /// `$F0..$FD` — SID-Wizard's "Separator NOP with section ID": a
    /// divider that does nothing to the sound and carries a number so
    /// you can tell your sections apart. SW draws it `--` (for `$F0`)
    /// through `-D`, which is where the ID shows.
    separator: u8,
    end, // $FE — the track halts here
    jump: u8, // $FF xx — byte offset, or $80|subtune
};

/// One decoded entry plus where it lives: `at` is the BYTE offset the
/// jump operands speak in, `len` is 1 or 2.
pub const SeqStep = struct { at: usize, len: usize, entry: SeqEntry };

pub const SeqIter = struct {
    seq: []const u8,
    pos: usize = 0,

    pub fn next(self: *SeqIter) ?SeqStep {
        if (self.pos >= self.seq.len) return null;
        const at = self.pos;
        const b = self.seq[at];
        self.pos += 1;
        const entry: SeqEntry = switch (b) {
            0x00 => .empty, // SW's own: "not used as pattern"
            0x01...0x7F => .{ .pattern = b },
            0x80...0x9F => .{ .transpose = @as(i8, @bitCast(b -% 0x90)) },
            0xA0...0xAF => .{ .volume = b & 0x0F },
            0xB0...0xEF => .{ .tempo = b - 0xB0 },
            0xF0...0xFD => .{ .separator = b },
            0xFE => .end,
            0xFF => blk: {
                const target = if (self.pos < self.seq.len) self.seq[self.pos] else 0;
                self.pos += 1;
                break :blk .{ .jump = target };
            },
        };
        return .{ .at = at, .len = self.pos - at, .entry = entry };
    }
};

/// How many entries a sequence holds (what the screen calls its length).
pub fn seqLen(seq: []const u8) usize {
    var it = SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// The entry a byte offset lands on — the conversion a jump's operand
/// needs before it can be shown as a row number. An offset that falls
/// INSIDE a two-byte entry (a corrupt or hand-made jump) answers with
/// the entry that contains it rather than inventing a position.
pub fn seqEntryAt(seq: []const u8, byte_off: usize) usize {
    var it = SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |s| : (n += 1) {
        if (byte_off < s.at + s.len) return n;
    }
    return n;
}

/// ... and back: the byte offset an entry index starts at.
pub fn seqByteAt(seq: []const u8, idx: usize) usize {
    var it = SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |s| : (n += 1) {
        if (n == idx) return s.at;
    }
    return seq.len;
}

/// SeqIter's inverse: an entry back into its one or two bytes. Total
/// with the decoder — `decode(encode(e)) == e` for every value the
/// editor can build, and `encode(decode(b)) == b` for every legal byte.
pub fn encodeEntry(e: SeqEntry, out: *[2]u8) []const u8 {
    switch (e) {
        .empty => out[0] = 0,
        .pattern => |p| out[0] = p & 0x7F,
        .transpose => |s| out[0] = 0x90 +% @as(u8, @bitCast(s)), // -16..+15
        .volume => |v| out[0] = 0xA0 | (v & 0x0F),
        // GOTCHAS "Zig 0.15": @min with a comptime bound range-narrows,
        // so the sum needs a full u8 on the left
        .tempo => |v| out[0] = 0xB0 + @as(u8, @min(v, 0x3F)),
        .separator => |b| out[0] = if (b >= 0xF0 and b <= 0xFD) b else 0xF0,
        .end => out[0] = 0xFE,
        .jump => |t| {
            out[0] = 0xFF;
            out[1] = t;
            return out[0..2];
        },
    }
    return out[0..1];
}

/// THE ONE STRUCTURAL OP: replace `old_len` bytes at `at` with `new`
/// (insert = replace nothing, delete = replace with nothing, and a kind
/// change that turns one byte into two is the same op). Builds the
/// edited sequence into `out` and RELOCATES every jump operand in the
/// same pass, by the rule "a jump keeps pointing at the entry it
/// pointed at": targets past the replaced bytes shift by the length
/// delta, targets inside them collapse to `at` (what slid into their
/// place), targets before them do not move. Subtune jumps name a
/// subtune, not a position, and are never touched.
///
/// Returns null instead of GROWING past SEQ_MAX (SID-Wizard's own
/// editor limit — and what keeps every relocated operand inside its 7
/// bits); shrinking an oversized foreign sequence stays legal. The
/// caller owns policy like "a track keeps at least one entry".
pub fn seqReplace(
    seq: []const u8,
    at: usize,
    old_len: usize,
    new: []const u8,
    out: *[SEQ_CAP]u8,
) ?[]u8 {
    if (at > seq.len) return null;
    // a truncated trailing `$FF` decodes as len 2 with one byte in the
    // file — clamp so the tail slice below cannot run past the end
    const real_old = @min(old_len, seq.len - at);
    const new_len = seq.len - real_old + new.len;
    if (new_len > SEQ_CAP) return null;
    if (new_len > seq.len and new_len > SEQ_MAX) return null;

    @memcpy(out[0..at], seq[0..at]);
    @memcpy(out[at..][0..new.len], new);
    @memcpy(out[at + new.len ..][0 .. seq.len - at - real_old], seq[at + real_old ..]);
    const result = out[0..new_len];

    // relocation: the NEW bytes are in pre-edit coordinates too (a
    // pasted copy of a jump means the entry the original meant), so one
    // walk over the result covers every operand, old and new alike
    var it = SeqIter{ .seq = result };
    while (it.next()) |s| {
        const t = switch (s.entry) {
            .jump => |t| t,
            else => continue,
        };
        if (t & 0x80 != 0 or s.len < 2) continue; // subtune / truncated
        const off: usize = t;
        const moved: usize = if (off >= at + real_old)
            off - real_old + new.len
        else if (off >= at and real_old > 0)
            at
        else
            continue;
        result[s.at + 1] = @intCast(@min(moved, 0x7F));
    }
    return result;
}

/// One glance-friendly text per entry, four glyphs at most: patterns
/// read as numbers and everything else as a symbol. Subtune jumps count
/// 1-based, like the SUBTUNE picker above the matrix.
/// THE NUMBERS ON SCREEN ARE HEX (m64, s48): pattern numbers, lengths
/// and positions all read in base 16, the tracker's own base — the row
/// gutter and the instrument columns always did, and mixing bases
/// inside one row is the thing that makes a number need a second look.
/// Musical quantities keep base 10 here (transpose is semitones), and
/// so do COUNTS elsewhere: a quantity is not an address.
pub fn entryText(e: SeqEntry, out: *[4]u8) []const u8 {
    return switch (e) {
        // SID-Wizard draws `$00` as dots and so do we — it is the empty
        // slot, and a number there would read as a phrase that plays
        .empty => "\u{00b7}\u{00b7}",
        .pattern => |p| std.fmt.bufPrint(out, "{X:0>2}", .{p}) catch "??",
        .transpose => |s| if (s == 0)
            " 00"
        else
            (std.fmt.bufPrint(out, "{c}{d:0>2}", .{
                @as(u8, if (s < 0) '-' else '+'), @abs(s),
            }) catch "+??"),
        .volume => |v| std.fmt.bufPrint(out, "V{d:0>2}", .{v}) catch "V??",
        .tempo => |v| std.fmt.bufPrint(out, "S{d:0>2}", .{v}) catch "S??",
        // SID-Wizard's own two characters: `--` for $F0, then `-1`..`-D`
        // — the SECTION ID is the second one, and drawing four dashes
        // for all fourteen threw it away (s73)
        .separator => |b| if (b == 0xF0)
            "--"
        else
            (std.fmt.bufPrint(out, "-{X}", .{b & 0x0F}) catch "--"),
        .end => "END",
        .jump => |target| if (target & 0x80 != 0)
            (std.fmt.bufPrint(out, "U{d:0>2}", .{(target & 0x7F) + 1}) catch "U??")
        else
            // the operand is a ROW NUMBER (displayEntry converts it), so
            // it is a position and reads hex like every other one. The
            // SUBTUNE above is not: it matches the subtune SELECTOR,
            // which counts 1-based in words.
            (std.fmt.bufPrint(out, "J{X:0>2}", .{target}) catch "J??"),
    };
}

/// THE JUMP OPERAND IS A ROW NUMBER on screen (SID-Wizard's own display
/// convention, and the one the SWI editor already uses for `$FE`): the
/// file stores a BYTE OFFSET, and the two stop agreeing the moment a
/// two-byte entry sits earlier in the list. Convert on the way out —
/// typed row numbers convert back through `seqByteAt` on the way in.
pub fn displayEntry(seq: []const u8, e: SeqEntry) SeqEntry {
    return switch (e) {
        .jump => |target| if (target & 0x80 != 0)
            e // a subtune jump names a subtune, not a position
        else
            .{ .jump = @intCast(@min(seqEntryAt(seq, target), 127)) },
        else => e,
    };
}


/// SW note text: note 1 = C-1 ... note $60 = B-8; FX values get symbols.
pub fn noteText(note: u8, buf: *[3]u8) []const u8 {
    if (note == 0) return "";
    if (note >= 0x60) {
        // VIBRATO $6x: the AMPLITUDE is the low nibble, and until s50
        // all sixteen bytes drew as a flat "vib" — a shipped tune's
        // $6A was indistinguishable from $60 on the page you compose
        // on. `vbX` is the column's own shape (C-5 = two chars of
        // identity + one of magnitude), and it sits with the other
        // three-character note-FX mnemonics.
        if (note <= 0x6F) {
            buf[0] = 'v';
            buf[1] = 'b';
            buf[2] = "0123456789ABCDEF"[note & 0x0F];
            return buf;
        }
        const s: []const u8 = switch (note) {
            0x78 => "prt",
            0x79 => "sy+",
            0x7A => "sy-",
            0x7B => "rg+",
            0x7C => "rg-",
            0x7D => "gt+",
            0x7E => "===", // gate off / rest
            else => "???",
        };
        return s;
    }
    const names = "C-C#D-D#E-F-F#G-G#A-A#B-";
    const n = note - 1;
    const semi = n % 12;
    buf[0] = names[semi * 2];
    buf[1] = names[semi * 2 + 1];
    buf[2] = '1' + n / 12;
    return buf;
}

pub fn authorTrim(h: *const Header) []const u8 {
    var end: usize = h.author.len;
    while (end > 0 and (h.author[end - 1] == ' ' or h.author[end - 1] == 0)) end -= 1;
    return h.author[0..end];
}

// ------------------------------------------------- THE 40-CHAR INFO FIELD
//
// SID-Wizard gives a tune ONE text field (`AUTHORPOS`, 40 characters at
// the header's tail) and a CONVENTION for putting two things in it:
// `AUTHOR:TITLE`. Its own exporter writes that shape (`SWMconvert`, and
// DUET's `exportInfoLine` has emitted it since the export landed), and
// the shipped tunes keep it — `HERMIT:STALKER BANDIT BASE RADIO MUSIC`,
// `NECROPOLO:SUBTUNE JUMPER`.
//
// So the cockpit shows it as the two fields it means, and joins them
// back on the way in. **Nothing calls `setInfo` unless a key was
// typed**, which is what keeps every untouched file byte-identical: a
// field that is only ever SPLIT for display cannot change padding, and
// a tune with no colon in it round-trips as its own title.

/// The AUTHOR half — everything before the first `:`, or nothing when
/// the field carries no colon (then it is all title).
pub fn infoAuthor(h: *const Header) []const u8 {
    const all = authorTrim(h);
    const i = std.mem.indexOfScalar(u8, all, ':') orelse return all[0..0];
    return all[0..i];
}

/// ... and the TITLE half: everything after it, or the whole field.
pub fn infoTitle(h: *const Header) []const u8 {
    const all = authorTrim(h);
    const i = std.mem.indexOfScalar(u8, all, ':') orelse return all;
    return all[i + 1 ..];
}

/// Write the two halves back as one field. Space-padded to 40, which is
/// what the template and every SW save carry; the colon is only emitted
/// when there IS an author, so a title-only tune stays title-only.
pub fn setInfo(h: *Header, author: []const u8, title: []const u8) void {
    var out: [40]u8 = @splat(' ');
    var n: usize = 0;
    for (author) |ch| {
        if (n >= out.len) break;
        out[n] = ch;
        n += 1;
    }
    if (author.len > 0 and n < out.len) {
        out[n] = ':';
        n += 1;
    }
    for (title) |ch| {
        if (n >= out.len) break;
        out[n] = ch;
        n += 1;
    }
    h.author = out;
}

// ---------------------------------------------------------------- tests

/// A corpus file's extension is one of the four formats (and names the
/// chip count — the same claim as the magic's fourth byte, which is why
/// the tests cross-check them).
///
/// CASE-INSENSITIVE since s58, when this became the OPEN dialog's
/// classifier too: the picker filters with `eqlIgnoreCase`, so a
/// `TUNE.SWS` off somebody else's disk is listed either way, and a
/// predicate that then said "not a module" would be the same stale-list
/// bug one level down.
pub fn isModuleName(name: []const u8) bool {
    for (&LAYOUTS) |*l| {
        if (std.ascii.endsWithIgnoreCase(name, l.ext)) return true;
    }
    return false;
}

const testfiles = @import("testfiles.zig");

/// How many tunes a set has for one, two, three and four chips, and how many
/// with more than one subtune.
const Census = struct { chips: [MAX_CHIPS]usize = @splat(0), multi_subtune: usize = 0 };

fn expectLoads(set: testfiles.Set, seen: *Census) !void {
    const gpa = std.testing.allocator;
    var walk = try set.open(gpa);
    defer walk.close();
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        const mod = load(gpa, f.bytes) catch |err| {
            std.debug.print("FAILED to load {s}: {}\n", .{ f.name, err });
            return err;
        };
        defer mod.deinit();
        try std.testing.expect(isModuleName(f.name));
        // the extension and the magic's fourth byte agree
        try std.testing.expect(std.mem.endsWith(u8, f.name, mod.layout.ext));
        seen.chips[mod.chips() - 1] += 1;
        try std.testing.expect(mod.header.fspeed >= 1 and mod.header.fspeed <= 8);
        try std.testing.expect(mod.patternCount() > 0);
        try std.testing.expect(mod.sequences.len % mod.tracks() == 0);
        // one orderlist per track per subtune, and at least one subtune
        try std.testing.expectEqual(
            mod.sequences.len,
            mod.subtuneCount() * mod.tracks(),
        );
        try std.testing.expect(mod.subtuneCount() >= 1);
        if (mod.subtuneCount() > 1) seen.multi_subtune += 1;
        for (mod.patterns[0..mod.patternCount()]) |p| {
            // the decoded stream and the file's row-count byte agree —
            // the invariant that makes rows_data the transport's truth
            // (the byte-walk ended at the $FF exactly where the row
            // count says; a mismatch would mean padded/cut playback)
            try std.testing.expectEqual(@as(usize, p.rows), p.rows_data.len);
        }
        for (mod.sequences) |q| try std.testing.expect(q.len > 0);
    }
}

test "corpus: the named tunes and m64's load with sane structure" {
    var named = Census{};
    try expectLoads(testfiles.NAMED_TUNES, &named);
    // all four formats are represented; two of the 1SID tunes are
    // DUET-authored (chord-demo.swm, the chord-table demo, and
    // phrase-lens.swm, M26's 16/64/32 mixed-length grid)
    try std.testing.expectEqual([MAX_CHIPS]usize{ 10, 2, 1, 1 }, named.chips);
    var m64 = Census{};
    try expectLoads(testfiles.M64_TUNES, &m64);
}

test "corpus: every one of SID-Wizard's 70 example tunes loads with sane structure" {
    var seen = Census{};
    try expectLoads(testfiles.ALL_TUNES_AND_ONE, &seen);
    try std.testing.expectEqual([MAX_CHIPS]usize{ 63, 3, 4, 1 }, seen.chips);
    // ... AND THE CORPUS CAN SEE A SECOND SUBTUNE AT ALL (s78): nothing in
    // the loader's subtune arithmetic has another witness out of a file.
    try std.testing.expectEqual(@as(usize, 9), seen.multi_subtune);
}

test "the four layouts: geometry the format guarantees" {
    for (&LAYOUTS, 1..) |*l, chips| {
        try std.testing.expectEqual(chips, @as(usize, l.chips));
        try std.testing.expectEqual(chips * VOICES, l.tracks());
        // AUTHORPOS == tuneheadersize - 40 in all four (settings.cfg)
        try std.testing.expectEqual(@as(usize, l.size), @as(usize, l.author) + 40);
        try std.testing.expect(l.size <= MAX_HEADER);
        // the mute/solo block is one byte per CHANNEL and fits the header
        try std.testing.expect(@as(usize, l.mute) + l.tracks() <= l.size);
        // the magic's 4th byte is the chip-count code, the extension follows
        try std.testing.expectEqual(l, layoutFor(l.magic).?);
        try std.testing.expectEqual(l, layoutForChips(chips));
        // no typed field lands inside the mute block or the author field
        for ([_]u8{ l.fspeed, l.defplen, l.seqamo, l.patamo, l.insamo, l.chordlen, l.tempolen, l.driver, l.tuning, l.hili }) |off| {
            try std.testing.expect(off < l.mute or off >= l.mute + l.tracks());
            try std.testing.expect(off < l.author);
        }
    }
    try std.testing.expectEqual(@as(?*const Layout, null), layoutFor("SWM2"));
}

test "childhood.sws: a 2SID module is six tracks over two chips" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/childhood.sws", 1 << 20);
    defer gpa.free(bytes);
    const mod = try load(gpa, bytes);
    defer mod.deinit();

    try std.testing.expectEqual(@as(usize, 2), mod.chips());
    try std.testing.expectEqual(@as(usize, 6), mod.tracks());
    try std.testing.expectEqual(@as(usize, 6), mod.sequences.len);
    try std.testing.expectEqual(@as(usize, 1), mod.subtuneCount());
    try std.testing.expectEqual(@as(usize, 73), mod.patternCount());
    try std.testing.expectEqual(@as(usize, 11), mod.instrumentCount());
    // the highlight that MOVED: byte 5 is a mute/solo $FF in 2SID, and
    // reading it there (the 1SID home) would report 255
    try std.testing.expectEqual(@as(u8, 4), mod.header.highlight);
    try std.testing.expectEqual(@as(u8, 0xFF), mod.raw_header[5]);
    try std.testing.expect(std.mem.startsWith(u8, authorTrim(&mod.header), "G. CHIUMMO"));
    // every track carries a real orderlist (SW writes dummy $FE ones for
    // unused tracks, so "non-empty" is the check, not "has patterns")
    for (mod.sequences) |s| try std.testing.expect(s.len > 0);
}

test "3SID and 4SID: the re-packed header parses too" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { path: []const u8, chips: usize, pats: usize, ins: usize }{
        .{ .path = "tests/corpus/swm/thizizda.swt", .chips = 3, .pats = 55, .ins = 12 },
        .{ .path = "tests/corpus/swm/4sid-example.swq", .chips = 4, .pats = 17, .ins = 11 },
    };
    for (cases) |c| {
        const bytes = try std.fs.cwd().readFileAlloc(gpa, c.path, 1 << 20);
        defer gpa.free(bytes);
        const mod = try load(gpa, bytes);
        defer mod.deinit();
        try std.testing.expectEqual(c.chips, mod.chips());
        try std.testing.expectEqual(c.chips * 3, mod.sequences.len);
        try std.testing.expectEqual(c.pats, mod.patternCount());
        try std.testing.expectEqual(c.ins, mod.instrumentCount());
        try std.testing.expectEqual(@as(u8, 4), mod.header.highlight);
        try std.testing.expectEqual(@as(u8, 64), mod.header.default_pattern_len);
        try std.testing.expect(std.mem.startsWith(u8, authorTrim(&mod.header), "HERMIT"));
    }
}

test "encodeEntry is SeqIter's inverse over every legal byte" {
    // one-byte kinds: decode -> encode gives the byte back, all 254
    var b: u8 = 0;
    while (b < 0xFE) : (b += 1) {
        const one = [_]u8{b};
        var it = SeqIter{ .seq = &one };
        const step = it.next().?;
        var out: [2]u8 = undefined;
        const enc = encodeEntry(step.entry, &out);
        try std.testing.expectEqual(@as(usize, 1), enc.len);
        try std.testing.expectEqual(b, enc[0]);
    }
    // the two-byte kind carries its operand through, both flavours
    for ([_]u8{ 0x00, 0x05, 0x7F, 0x80, 0x83 }) |t| {
        const two = [_]u8{ 0xFF, t };
        var it = SeqIter{ .seq = &two };
        const step = it.next().?;
        var out: [2]u8 = undefined;
        try std.testing.expectEqualSlices(u8, &two, encodeEntry(step.entry, &out));
    }
    // $FE is END and encodes back as itself
    var out: [2]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &[_]u8{0xFE}, encodeEntry(.end, &out));
}

// THE RELOCATION RULE: a jump keeps pointing at the entry it pointed
// at. The fixture walks P01 TR-2 V05 S06 ---- P02 J(->P02); the jump's
// operand is byte 5.
test "seqReplace relocates jump operands through insert, delete, resize" {
    const seq = [_]u8{ 0x01, 0x8E, 0xA5, 0xB6, 0xF0, 0x02, 0xFF, 0x05 };
    var out: [SEQ_CAP]u8 = undefined;

    // insert one byte at the front: everything shifts, the jump follows
    {
        const r = seqReplace(&seq, 0, 0, &[_]u8{0x03}, &out).?;
        try std.testing.expectEqualSlices(
            u8,
            &[_]u8{ 0x03, 0x01, 0x8E, 0xA5, 0xB6, 0xF0, 0x02, 0xFF, 0x06 },
            r,
        );
    }
    // insert AFTER the target: the target does not move
    {
        const r = seqReplace(&seq, 6, 0, &[_]u8{0x04}, &out).?;
        try std.testing.expectEqual(@as(u8, 0x05), r[8]); // operand
        try std.testing.expectEqual(@as(u8, 0x04), r[6]);
    }
    // delete before the target: the target slides back
    {
        const r = seqReplace(&seq, 2, 1, &.{}, &out).?; // drop V05
        try std.testing.expectEqualSlices(
            u8,
            &[_]u8{ 0x01, 0x8E, 0xB6, 0xF0, 0x02, 0xFF, 0x04 },
            r,
        );
    }
    // delete the TARGETED entry: the jump points at what slid in
    {
        const r = seqReplace(&seq, 5, 1, &.{}, &out).?; // drop P02
        try std.testing.expectEqual(@as(u8, 0x05), r[6]); // now the FF itself
    }
    // a kind change that RESIZES: P02 (one byte) becomes a jump (two).
    // The old jump targeted the replaced entry, so it tracks the
    // REPLACEMENT (still byte 5) — the row is still that row.
    {
        const r = seqReplace(&seq, 5, 1, &[_]u8{ 0xFF, 0x00 }, &out).?;
        try std.testing.expectEqualSlices(
            u8,
            &[_]u8{ 0x01, 0x8E, 0xA5, 0xB6, 0xF0, 0xFF, 0x00, 0xFF, 0x05 },
            r,
        );
    }
    // subtune operands are subtunes, not positions: never relocated
    {
        const sub = [_]u8{ 0x01, 0xFF, 0x81 };
        const r = seqReplace(&sub, 0, 0, &[_]u8{0x02}, &out).?;
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x02, 0x01, 0xFF, 0x81 }, r);
    }
    // value edit in place: same length, nothing else moves
    {
        const r = seqReplace(&seq, 0, 1, &[_]u8{0x07}, &out).?;
        try std.testing.expectEqualSlices(
            u8,
            &[_]u8{ 0x07, 0x8E, 0xA5, 0xB6, 0xF0, 0x02, 0xFF, 0x05 },
            r,
        );
    }
}

test "seqReplace: the edges — truncated $FF, the growth cap, bad at" {
    var out: [SEQ_CAP]u8 = undefined;
    // a trailing $FF decodes as a 2-byte entry with 1 byte in the file;
    // replacing it must not read past the end
    const trunc = [_]u8{ 0x01, 0xFF };
    const r = seqReplace(&trunc, 1, 2, &[_]u8{0xFE}, &out).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0xFE }, r);

    // growth stops at SEQ_MAX (SID-Wizard's own limit) ...
    var long: [SEQ_MAX]u8 = @splat(0x01);
    try std.testing.expectEqual(
        @as(?[]u8, null),
        seqReplace(&long, 0, 0, &[_]u8{0x02}, &out),
    );
    // ... but shrinking an oversized foreign sequence stays legal
    var huge: [200]u8 = @splat(0x01);
    const shrunk = seqReplace(&huge, 0, 1, &.{}, &out).?;
    try std.testing.expectEqual(@as(usize, 199), shrunk.len);
    // and an `at` past the end refuses instead of slicing off the cliff
    try std.testing.expectEqual(@as(?[]u8, null), seqReplace(&trunc, 3, 0, &.{}, &out));
}

test "setSeq: capacity-backed publish, pointer never moves" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const seqs = try gpa.alloc([]u8, 1);
    seqs[0] = try allocSeq(gpa, &[_]u8{ 0x01, 0xFF, 0x00 });
    mod.* = .{
        .allocator = gpa,
        .header = undefined,
        .sequences = seqs,
        .patterns = try allocPatternTable(gpa, 0, 64),
        .instruments = try gpa.alloc(swinst.SwInstrument, 0),
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    const base = mod.sequences[0].ptr;
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0x02, 0xFF, 0x00 })); // grow
    try std.testing.expectEqual(base, mod.sequences[0].ptr);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x02, 0xFF, 0x00 }, mod.sequences[0]);
    try std.testing.expect(mod.setSeq(0, &[_]u8{0x05})); // shrink
    try std.testing.expectEqual(base, mod.sequences[0].ptr);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x05}, mod.sequences[0]);
    try std.testing.expect(!mod.setSeq(0, &.{})); // empty is not a sequence
    try std.testing.expect(!mod.setSeq(1, &[_]u8{1})); // no such track
}

test "setPatternLen/setPatternRows: capacity-backed, pointer never moves" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const pats = try allocPatternTable(gpa, 2, 64);
    const src = [_]Row{
        .{ .note = 0x20, .ins = 1 },
        .{ .note = 0x22 },
        .{},
        .{ .note = 0x24, .ins = 2, .fx = 0x03, .val = 0x40 },
    };
    pats[0] = .{ .rows_data = try allocPatternRows(gpa, &src), .rows = 4 };
    // pats[1..] stay on the shared silence until something claims them
    mod.* = .{
        .allocator = gpa,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 64,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = try gpa.alloc([]u8, 0),
        .patterns = pats,
        .instruments = try gpa.alloc(swinst.SwInstrument, 0),
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    const base = mod.patterns[0].rows_data.ptr;
    // grow: the new rows arrive EMPTY, the pointer holds
    try std.testing.expect(mod.setPatternLen(0, 7));
    try std.testing.expectEqual(base, mod.patterns[0].rows_data.ptr);
    try std.testing.expectEqual(@as(usize, 7), mod.patterns[0].rows_data.len);
    try std.testing.expectEqual(@as(u8, 7), mod.patterns[0].rows);
    try std.testing.expectEqual(Row{}, mod.patterns[0].rows_data[6]);
    try std.testing.expectEqual(@as(u8, 0x24), mod.patterns[0].rows_data[3].note);
    // shrink: length-first, content stays in the buffer for undo blobs
    try std.testing.expect(mod.setPatternLen(0, 2));
    try std.testing.expectEqual(@as(usize, 2), mod.patterns[0].rows_data.len);
    // the undo road restores dropped CONTENT, not just the length
    try std.testing.expect(mod.setPatternRows(0, &src));
    try std.testing.expectEqual(base, mod.patterns[0].rows_data.ptr);
    try std.testing.expectEqualSlices(Row, &src, mod.patterns[0].rows_data);
    // the rails: 0 rows, past ROWS_CAP, past the address space
    try std.testing.expect(!mod.setPatternLen(0, 0));
    try std.testing.expect(!mod.setPatternLen(0, ROWS_CAP + 1));
    try std.testing.expect(mod.setPatternLen(0, ROWS_CAP)); // the cap itself is legal
    // M27: an UNTOUCHED slot is no longer read-only — setting its length
    // is a decision, so it claims the slot and takes the value
    try std.testing.expect(!mod.patterns[1].live());
    try std.testing.expect(mod.setPatternLen(1, 8));
    try std.testing.expect(mod.patterns[1].live());
    try std.testing.expectEqual(@as(usize, 8), mod.patterns[1].len());
    // only a number this song does not HAVE is refused
    try std.testing.expect(!mod.setPatternLen(PATTERNS_CAP, 8));
}

test "combinationRows: the axis is the UNION of the shown phrases" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const pats = try allocPatternTable(gpa, 3, 64);
    var six: [6]Row = @splat(.{});
    var fortyeight: [48]Row = @splat(.{});
    var twentyfour: [24]Row = @splat(.{});
    pats[0] = .{ .rows_data = try allocPatternRows(gpa, &six), .rows = 6 };
    pats[1] = .{ .rows_data = try allocPatternRows(gpa, &fortyeight), .rows = 48 };
    pats[2] = .{ .rows_data = try allocPatternRows(gpa, &twentyfour), .rows = 24 };
    mod.* = .{
        .allocator = gpa,
        .header = undefined,
        .sequences = try gpa.alloc([]u8, 0),
        .patterns = pats,
        .instruments = try gpa.alloc(swinst.SwInstrument, 0),
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    // clear-sky's own shape: a 6-row phrase beside a 48-row one
    try std.testing.expectEqual(@as(usize, 48), combinationRows(mod, &.{ 0, 2, 1 }));
    // the same phrase on two columns is still its own length
    try std.testing.expectEqual(@as(usize, 6), combinationRows(mod, &.{ 0, 0, 0 }));
    // one column is just that column
    try std.testing.expectEqual(@as(usize, 24), combinationRows(mod, &.{2}));
    // M27: slots 40 and 99 EXIST (empty, at the module's default length),
    // so a column showing one contributes that length — which is the
    // point: those phrase numbers are editable, so they must be drawable
    try std.testing.expectEqual(@as(usize, 64), combinationRows(mod, &.{ 0, 99, 40 }));
    try std.testing.expectEqual(@as(usize, 64), combinationRows(mod, &.{ 99, 40 }));
    // past the address space contributes nothing, and never zeroes the axis
    try std.testing.expectEqual(@as(usize, 6), combinationRows(mod, &.{ 0, PATTERNS_CAP }));
    try std.testing.expectEqual(@as(usize, 1), combinationRows(mod, &.{PATTERNS_CAP}));
    try std.testing.expectEqual(@as(usize, 1), combinationRows(mod, &.{}));
    // a resize moves the axis with it — the whole point of the function
    try std.testing.expect(mod.setPatternLen(0, 64));
    try std.testing.expectEqual(@as(usize, 64), combinationRows(mod, &.{ 0, 2, 1 }));
    // and Pattern.len() is what it reads: the truth, not the file byte
    try std.testing.expectEqual(@as(usize, 64), mod.patterns[0].len());
    try std.testing.expectEqual(mod.patterns[0].rows_data.len, mod.patterns[0].len());
}

test "M27: every phrase number exists, and the first keystroke pays for one" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const pats = try allocPatternTable(gpa, 1, 32);
    pats[0] = .{ .rows_data = try allocPatternRows(gpa, &[_]Row{ .{ .note = 0x20 }, .{} }), .rows = 2 };
    mod.* = .{
        .allocator = gpa,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 32,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = try gpa.alloc([]u8, 0),
        .patterns = pats,
        .instruments = try gpa.alloc(swinst.SwInstrument, 0),
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    // THE ADDRESS SPACE is the whole table from birth — nothing creates
    try std.testing.expectEqual(PATTERNS_CAP, mod.patterns.len);
    // ... and an untyped-in phrase already HAS its length, drawn and
    // played as empty rows, so the number is usable straight away
    try std.testing.expectEqual(@as(usize, 32), mod.patterns[40].len());
    try std.testing.expect(!mod.patterns[40].live());
    try std.testing.expectEqual(Row{}, mod.patterns[40].rowAt(31));
    // THE SHARED SILENCE: every empty slot borrows the same block
    try std.testing.expectEqual(mod.patterns[40].rows_data.ptr, mod.patterns[99].rows_data.ptr);

    // the first keystroke pays for it — same LENGTH, private pointer,
    // which is what makes the publish safe under a running transport
    const base = mod.patterns.ptr;
    try std.testing.expect(mod.materializePattern(40));
    try std.testing.expectEqual(base, mod.patterns.ptr);
    try std.testing.expect(mod.patterns[40].live());
    try std.testing.expectEqual(@as(usize, 32), mod.patterns[40].len());
    try std.testing.expect(mod.patterns[40].rows_data.ptr != mod.patterns[99].rows_data.ptr);
    mod.patterns[40].rows_data[0] = .{ .note = 0x25, .ins = 1 };
    try std.testing.expect(!mod.patternIsBlank(40));
    try std.testing.expect(mod.patternIsBlank(99));
    // idempotent, and the content survives a second call
    try std.testing.expect(mod.materializePattern(40));
    try std.testing.expectEqual(@as(u8, 0x25), mod.patterns[40].rows_data[0].note);
    // out of range is the only refusal left
    try std.testing.expect(!mod.materializePattern(PATTERNS_CAP));
}

test "addSubtune: the length moves, the pointers do not, and the format caps it" {
    const gpa = std.testing.allocator;
    const mod = try createTemplate(gpa, 1);
    defer mod.deinit();

    // a fresh `.swm` opens on ONE subtune over room for SID-Wizard's
    // eight (`SWM-spec.src:5`)
    try std.testing.expectEqual(@as(usize, 1), mod.subtuneCount());
    try std.testing.expectEqual(@as(usize, 8), mod.subtuneCap());
    const seq_base = mod.sequences.ptr;
    const tem_base = mod.subtune_tempos.ptr;
    const first_base = mod.sequences[0].ptr;

    // ... and the second one is a LENGTH MOVE: no table reallocates, no
    // orderlist that already existed goes anywhere
    try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());
    try std.testing.expectEqual(@as(usize, 2), mod.subtuneCount());
    try std.testing.expectEqual(seq_base, mod.sequences.ptr);
    try std.testing.expectEqual(tem_base, mod.subtune_tempos.ptr);
    try std.testing.expectEqual(first_base, mod.sequences[0].ptr);
    // subtune 1 is untouched: 01/02/03 then END
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0xFE }, mod.sequences[0]);
    // ONE PHRASE PER TRACK, and the numbers subtune 1 does not place
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x04, 0xFE }, mod.sequences[3]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x05, 0xFE }, mod.sequences[4]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x06, 0xFE }, mod.sequences[5]);
    // ... with SID-Wizard's own default funktempo pair (settings.cfg)
    try std.testing.expectEqualSlices(u8, &DEF_SUBTEMPO, &mod.subtune_tempos[1]);
    try std.testing.expectEqual(@as(usize, 2), mod.subtune_tempos.len);

    // the editor reaches it: SEQ_CAP is still behind every new orderlist
    try std.testing.expect(mod.setSeq(3, &[_]u8{ 0x04, 0x07, 0xFF, 0x00 }));
    try std.testing.expectEqual(first_base, mod.sequences[0].ptr);

    // eight is the cap, and the ninth is a plain refusal
    var made: usize = 2;
    while (mod.addSubtune()) |_| made += 1;
    try std.testing.expectEqual(@as(usize, 8), made);
    try std.testing.expectEqual(@as(usize, 8), mod.subtuneCount());
    try std.testing.expectEqual(@as(?usize, null), mod.addSubtune());
}

test "addSubtune: the caps are SID-Wizard's own, and an exact table refuses" {
    const gpa = std.testing.allocator;
    // 3SID and 4SID hold ONE subtune (`settings.cfg:128/157`) — a tune
    // DUET grew a second one into could not be opened in the editor it
    // belongs to
    for ([_]usize{ 3, 4 }) |chips| {
        const mod = try createTemplate(gpa, chips);
        defer mod.deinit();
        try std.testing.expectEqual(@as(usize, 1), mod.subtuneCap());
        try std.testing.expectEqual(@as(?usize, null), mod.addSubtune());
    }
    { // 2SID: exactly two, six orderlists each
        const mod = try createTemplate(gpa, 2);
        defer mod.deinit();
        try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());
        try std.testing.expectEqual(@as(usize, 12), mod.sequences.len);
        try std.testing.expectEqualSlices(u8, &[_]u8{ 0x07, 0xFE }, mod.sequences[6]);
        try std.testing.expectEqual(@as(?usize, null), mod.addSubtune());
    }
    { // a hand-built module has an EXACT table and is not growable
        const mod = try gpa.create(SwModule);
        const seqs = try gpa.alloc([]u8, 3);
        for (seqs) |*s| s.* = try allocSeq(gpa, &[_]u8{ 0x01, 0xFE });
        mod.* = .{
            .allocator = gpa,
            .header = undefined,
            .sequences = seqs,
            .patterns = try allocPatternTable(gpa, 1, 64),
            .instruments = try gpa.alloc(swinst.SwInstrument, 0),
            .chords = try gpa.alloc(u8, 0),
            .chord_bases = @splat(0),
            .tempo_table = try gpa.alloc(u8, 0),
            .tempo_prog_bases = @splat(0),
            .subtune_tempos = try allocSubtuneTempos(gpa, 1, 0),
        };
        defer mod.deinit();
        try std.testing.expectEqual(@as(?usize, null), mod.addSubtune());
    }
}

test "addSubtune: a phrase somebody typed in is not a FREE phrase" {
    const gpa = std.testing.allocator;
    const mod = try createTemplate(gpa, 1);
    defer mod.deinit();
    // 04 holds work nothing places (the save report's own subject), and
    // 05 is placed by subtune 1 — so the new subtune opens on 06 07 08
    try std.testing.expect(mod.materializePattern(3));
    mod.patterns[3].rows_data[0] = .{ .note = 0x25, .ins = 1 };
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0x05, 0xFE }));
    try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x06, 0xFE }, mod.sequences[3]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x07, 0xFE }, mod.sequences[4]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x08, 0xFE }, mod.sequences[5]);
}

test "THE SLOT LAW, the bank: clearing W02 never moves W03, and the add goes back into the hole" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const bank = try allocInstBank(gpa, 1, 3);
    for (&[_]u8{ 'A', 'B', 'C' }, 0..) |ch, i| {
        bank[i] = swinst.defaultInstrument();
        bank[i].name = @splat(' ');
        bank[i].name[0] = ch;
    }
    mod.* = .{
        .allocator = gpa,
        .header = undefined,
        .sequences = try gpa.alloc([]u8, 0),
        .patterns = try allocPatternTable(gpa, 0, 64),
        .instruments = bank,
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    // the ADDRESS SPACE is the 1-chip cap; the CONTENT is three
    try std.testing.expectEqual(instBankCap(1), mod.instruments.len);
    try std.testing.expectEqual(@as(usize, 3), mod.instrumentCount());
    try std.testing.expectEqual(@as(?usize, 3), mod.firstBlankInstrument());

    // CLEAR W02 — and W03 is still W03, which is the whole block
    mod.instruments[1] = swinst.blankInstrument();
    try std.testing.expectEqual(@as(u8, 'A'), mod.instruments[0].name[0]);
    try std.testing.expectEqual(@as(u8, 'C'), mod.instruments[2].name[0]);
    try std.testing.expectEqual(@as(usize, 3), mod.instrumentCount()); // C still saves

    // ... and the next add falls into the HOLE, not onto the end
    var d = swinst.defaultInstrument();
    d.name = @splat(' ');
    d.name[0] = 'D';
    try std.testing.expectEqual(@as(?usize, 1), mod.addInstrument(d));
    try std.testing.expectEqual(@as(u8, 'D'), mod.instruments[1].name[0]);
    try std.testing.expectEqual(@as(u8, 'C'), mod.instruments[2].name[0]);

    // fill it and the ceiling is a plain refusal — SID-Wizard's own
    for (mod.instruments) |*slot| {
        if (slot.isBlank()) slot.* = d;
    }
    try std.testing.expectEqual(@as(?usize, null), mod.firstBlankInstrument());
    try std.testing.expectEqual(@as(?usize, null), mod.addInstrument(d));
}


test "patternStreamLen mirrors the writer's per-row arithmetic" {
    // empty row 1 · bare note 1 · note+ins 2 · small-FX 3 · big-FX 4
    const rows = [_]Row{
        .{},
        .{ .note = 0x20 },
        .{ .note = 0x21, .ins = 3 },
        .{ .note = 0x22, .ins = 3, .fx = 0x21 },
        .{ .note = 0x23, .ins = 3, .fx = 0x03, .val = 0x10 },
    };
    try std.testing.expectEqual(@as(usize, 1 + 1 + 1 + 2 + 3 + 4), patternStreamLen(&rows));
    // 248 empty rows + terminator = exactly the writer's 249 ceiling
    const empties: [ROWS_CAP]Row = @splat(.{});
    try std.testing.expectEqual(@as(usize, 249), patternStreamLen(&empties));
}

test "entryText/displayEntry: glyphs, and the operand-as-row convention" {
    var b: [4]u8 = undefined;
    // ADDRESSES ARE HEX (s48): the pattern number and the jump's row.
    // The QUANTITIES beside them are not — transpose is semitones, and
    // volume/tempo are levels.
    try std.testing.expectEqualStrings("05", entryText(.{ .pattern = 5 }, &b));
    try std.testing.expectEqualStrings("1F", entryText(.{ .pattern = 31 }, &b));
    try std.testing.expectEqualStrings("-02", entryText(.{ .transpose = -2 }, &b));
    try std.testing.expectEqualStrings("+15", entryText(.{ .transpose = 15 }, &b));
    try std.testing.expectEqualStrings(" 00", entryText(.{ .transpose = 0 }, &b));
    try std.testing.expectEqualStrings("V05", entryText(.{ .volume = 5 }, &b));
    try std.testing.expectEqualStrings("S06", entryText(.{ .tempo = 6 }, &b));
    // SID-Wizard's own separator glyphs: `--` for $F0, then the SECTION
    // ID as the second character (s73, its manual: "Separator is seen as
    // '--' to '-D'")
    try std.testing.expectEqualStrings("--", entryText(.{ .separator = 0xF0 }, &b));
    try std.testing.expectEqualStrings("-7", entryText(.{ .separator = 0xF7 }, &b));
    try std.testing.expectEqualStrings("-D", entryText(.{ .separator = 0xFD }, &b));
    // ... and `$00` is the EMPTY slot, drawn as dots the way SW draws it
    // ("if zero, display dots - zero has special meaning now, not used
    // as pattern" — displayer2.inc)
    // two dots, the width SW draws it at and the width the view already
    // draws a row a short track does not have — one "nothing" glyph
    try std.testing.expectEqualStrings("\u{00b7}\u{00b7}", entryText(.empty, &b));
    var eb: [2]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &[_]u8{0}, encodeEntry(.empty, &eb));
    var zit = SeqIter{ .seq = &[_]u8{0} };
    try std.testing.expectEqual(SeqEntry.empty, zit.next().?.entry);
    try std.testing.expectEqualStrings("END", entryText(.end, &b));
    try std.testing.expectEqualStrings("J05", entryText(.{ .jump = 5 }, &b));
    try std.testing.expectEqualStrings("J0A", entryText(.{ .jump = 10 }, &b));
    // subtune jumps read 1-based, like the SUBTUNE picker
    try std.testing.expectEqualStrings("U01", entryText(.{ .jump = 0x80 }, &b));
    try std.testing.expectEqualStrings("U03", entryText(.{ .jump = 0x82 }, &b));
    // byte 5 in P01 TR-2 V05 S06 ---- P02 J.. is ENTRY 5
    const seq = [_]u8{ 0x01, 0x8E, 0xA5, 0xB6, 0xF0, 0x02, 0xFF, 0x05 };
    const shown = displayEntry(&seq, .{ .jump = 5 });
    try std.testing.expectEqual(@as(u8, 5), shown.jump);
    const shown2 = displayEntry(&[_]u8{ 0xFF, 0x00, 0x01 }, .{ .jump = 2 });
    try std.testing.expectEqual(@as(u8, 1), shown2.jump); // after a 2-byte entry
}

test "demo-example decodes to the researched values" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20);
    defer gpa.free(bytes);
    const mod = try load(gpa, bytes);
    defer mod.deinit();

    try std.testing.expectEqual(@as(u8, 2), mod.header.fspeed); // 2x multispeed
    try std.testing.expectEqual(@as(usize, 1), mod.subtuneCount());
    try std.testing.expectEqual(@as(usize, 3), mod.patternCount());
    try std.testing.expectEqual(@as(usize, 6), mod.instrumentCount());
    // sequences: [01 FF 00] [02 FF 00] [03 FF 00] (pattern n, loop to 0)
    for (mod.sequences, 0..) |s, t| {
        try std.testing.expectEqual(@as(usize, 3), s.len);
        try std.testing.expectEqual(@as(u8, @intCast(t + 1)), s[0]);
        try std.testing.expectEqual(@as(u8, 0xFF), s[1]);
        try std.testing.expectEqual(@as(u8, 0x00), s[2]);
    }
    const author = authorTrim(&mod.header);
    try std.testing.expect(std.mem.startsWith(u8, author, "HERMIT"));
}

// ------------------------------------------------- THE SLOT LAW (M27)

test "slot law: the SW counts derive, and the REFERENCE FLOORS hold" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const pats = try allocPatternTable(gpa, 4, 64);
    for (pats) |*p| {
        var empty: [8]Row = @splat(.{});
        p.* = .{ .rows_data = try allocPatternRows(gpa, &empty), .rows = 8 };
    }
    const seqs = try gpa.alloc([]u8, 1);
    seqs[0] = try allocSeq(gpa, &[_]u8{ 0x01, 0xFF, 0x00 });
    const insts = try gpa.alloc(swinst.SwInstrument, 3);
    insts[0] = swinst.defaultInstrument(); // named: content
    insts[1] = swinst.blankInstrument();
    insts[2] = swinst.blankInstrument();
    mod.* = .{
        .allocator = gpa,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 8,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = seqs,
        .patterns = pats,
        .instruments = insts,
        .chords = try gpa.alloc(u8, 0),
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    // INSTRUMENTS: two blank slots above a named one -> insamo 1
    try std.testing.expectEqual(@as(usize, 1), mod.instrumentCount());
    mod.instruments[2].data[swinst.OFF_AD] = 0x0A;
    try std.testing.expectEqual(@as(usize, 3), mod.instrumentCount());
    mod.instruments[2] = swinst.blankInstrument();

    // PATTERNS: all four empty, but the orderlist PLACES number 1, and
    // a placed pattern must exist even when it is silent — the C64
    // player indexes the table directly.
    try std.testing.expectEqual(@as(usize, 1), mod.highestPlacedPattern());
    try std.testing.expectEqual(@as(usize, 1), mod.patternCount());
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0x03, 0xFF, 0x00 }));
    try std.testing.expectEqual(@as(usize, 3), mod.patternCount()); // the FLOOR
    mod.patterns[3].rows_data[0] = .{ .note = 0x25 };
    try std.testing.expectEqual(@as(usize, 4), mod.patternCount()); // content wins
    mod.patterns[3].rows_data[0] = .{};
    // a RESIZED pattern is content too (the header's default is 8)
    try std.testing.expect(mod.setPatternLen(3, 16));
    try std.testing.expectEqual(@as(usize, 4), mod.patternCount());
}

test "slot law: chordsSavedLen cuts trailing empties, but not a NAMED one" {
    const gpa = std.testing.allocator;
    const mod = try gpa.create(SwModule);
    const insts = try gpa.alloc(swinst.SwInstrument, 1);
    insts[0] = swinst.defaultInstrument();
    const cbuf = try gpa.alloc(u8, CHORDS_CAP);
    @memset(cbuf, 0);
    // chord 1 = {00 04 07 loop}, chords 2..5 = bare $7E (untouched)
    const packed_bytes = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x7E, 0x7E, 0x7E, 0x7E };
    @memcpy(cbuf[0..packed_bytes.len], &packed_bytes);
    mod.* = .{
        .allocator = gpa,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 8,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = try gpa.alloc([]u8, 0),
        .patterns = try allocPatternTable(gpa, 0, 64),
        .instruments = insts,
        .chords = cbuf[0..packed_bytes.len],
        .chords_cap = CHORDS_CAP,
        .chord_bases = @splat(0),
        .tempo_table = try gpa.alloc(u8, 0),
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = try gpa.alloc([2]u8, 0),
    };
    defer mod.deinit();

    // the instrument's default-chord byte is 1, so only chord 1 is named
    try std.testing.expectEqual(@as(usize, 1), mod.highestNamedChord());
    try std.testing.expectEqual(@as(usize, 4), mod.chordsSavedLen());

    // ... name chord 4 and the empties BELOW it have to survive, or the
    // number would re-resolve to chord 1 on the next load
    mod.instruments[0].data[swinst.OFF_DEF_CHORD] = 4;
    try std.testing.expectEqual(@as(usize, 7), mod.chordsSavedLen());

    // a chord with notes in it is never cut
    mod.instruments[0].data[swinst.OFF_DEF_CHORD] = 1;
    mod.chords[7] = 0x05;
    mod.chords = cbuf[0..9];
    mod.chords[8] = 0x7E;
    try std.testing.expectEqual(@as(usize, 9), mod.chordsSavedLen());
}

test "tempoBudget: SID-Wizard's own packer bounds, per chip count" {
    // packdepack.inc:233 caps the packer at TempoTableLen-(RESTEMP-
    // TEMPOTBL); the depacker restores one byte fewer (line 468)
    try std.testing.expectEqual(@as(usize, 119), tempoBudget(1));
    try std.testing.expectEqual(@as(usize, 113), tempoBudget(2));
    try std.testing.expectEqual(@as(usize, 107), tempoBudget(3));
    try std.testing.expectEqual(@as(usize, 101), tempoBudget(4));
    try std.testing.expect(tempoBudget(1) < TEMPO_CAP);
}

test "computeTempoBases: program n starts after the (n-1)th terminator" {
    var bases: [64]u8 = undefined;
    // easyliving's opening shape: [0B 8B][06 85][09 08 08 88] ...
    const tbl = [_]u8{ 0x0B, 0x8B, 0x06, 0x85, 0x09, 0x08, 0x08, 0x88 };
    computeTempoBases(&tbl, &bases);
    try std.testing.expectEqual(@as(u8, 0), bases[0]); // program 1
    try std.testing.expectEqual(@as(u8, 2), bases[1]); // program 2
    try std.testing.expectEqual(@as(u8, 4), bases[2]); // program 3
    // a terminator on the LAST byte opens no base (the loader's rule)
    try std.testing.expectEqual(@as(u8, 0), bases[3]);
    computeTempoBases(&.{}, &bases);
    try std.testing.expectEqual(@as(u8, 0), bases[1]);
}

test "setTempoTable: the publish discipline and the capacity refusal" {
    const gpa = std.testing.allocator;
    const mod = try createTemplate(gpa, 1);
    defer mod.deinit();

    // the template is born EMPTY but capacity-backed (SW saves an
    // empty tune with ZERO tempo bytes — the editor's "00" row is its
    // RAM dummy, not the file)
    try std.testing.expectEqual(@as(usize, 0), mod.tempo_table.len);
    try std.testing.expectEqual(TEMPO_CAP, mod.tempo_cap);
    // ... and carries SID-Wizard's exact defsubtempo pair, parked
    // byte bit7-set and all (settings.cfg:305-306)
    try std.testing.expectEqual(DEF_SUBTEMPO, mod.subtune_tempos[0]);

    // grow: congabeat's shuffle groove
    const groove = [_]u8{ 0x0A, 0x0A, 0x0A, 0x0A, 0x0A, 0x0A, 0x05, 0x0A, 0x8A };
    const ptr_before = mod.tempo_table.ptr;
    try std.testing.expect(mod.setTempoTable(&groove));
    try std.testing.expectEqualSlices(u8, &groove, mod.tempo_table);
    try std.testing.expectEqual(ptr_before, mod.tempo_table.ptr); // never moves
    try std.testing.expectEqual(@as(u8, 0), mod.tempo_prog_bases[0]);
    try std.testing.expectEqual(@as(u8, 0), mod.tempo_prog_bases[1]); // one program only

    // shrink back to empty
    try std.testing.expect(mod.setTempoTable(&.{}));
    try std.testing.expectEqual(@as(usize, 0), mod.tempo_table.len);
    try std.testing.expectEqual(ptr_before, mod.tempo_table.ptr);

    // the capacity rail refuses; so does a table nothing backs
    const too_big = [_]u8{0x06} ** (TEMPO_CAP + 1);
    try std.testing.expect(!mod.setTempoTable(&too_big));
    var exact = SwModule{
        .allocator = gpa,
        .header = mod.header,
        .sequences = &.{},
        .patterns = &.{},
        .instruments = &.{},
        .chords = &.{},
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &.{},
    };
    try std.testing.expect(!exact.setTempoTable(&groove));

    // the pair setter writes in place and bounds-checks
    try std.testing.expect(mod.setSubtuneTempo(0, .{ 0x85, 0x83 }));
    try std.testing.expectEqual([2]u8{ 0x85, 0x83 }, mod.subtune_tempos[0]);
    try std.testing.expect(!mod.setSubtuneTempo(9, .{ 0x85, 0x83 }));
}
