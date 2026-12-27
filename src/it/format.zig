//! Impulse Tracker structures — in-memory model + display helpers.
//!
//! Format reference: ITTECH.TXT. schismtracker/OpenMPT are used as
//! behavioral oracles only (internal_docs/RESEARCH-NOTES.md has the landmark map).

const std = @import("std");

// --------------------------------------------------------------- notes
// Cell.note: 0 = empty, 1..120 = C-0..B-9 (file value + 1), then:
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

pub const VolCmd = enum(u8) {
    none,
    vol, // 0-64
    pan, // 0-64
    fine_vol_up, // a
    fine_vol_down, // b
    vol_slide_up, // c
    vol_slide_down, // d
    porta_down, // e
    porta_up, // f
    tone_porta, // g (table index 0-9)
    vibrato, // h (depth)
};

pub const Cell = struct {
    note: u8 = 0,
    ins: u8 = 0, // 0 = empty, 1-based
    volcmd: VolCmd = .none,
    volparam: u8 = 0,
    fx: u8 = 0, // 0 = none, 1..26 = A..Z
    fxparam: u8 = 0,

    pub fn isEmpty(self: Cell) bool {
        return self.note == 0 and self.ins == 0 and self.volcmd == .none and self.fx == 0;
    }
};

pub const MAX_CHANNELS: usize = 64;

/// The narrowest a song ever DRAWS. Not a format rule — every `.it`
/// carries all 64 channels — but a one-channel tune shown as one column
/// is a page with nothing on it, so the derived width floors here.
pub const MIN_CHANNELS: usize = 4;

/// THE SHARED SILENCE (M27). 254 pattern slots × 64 rows × 64 channels
/// of real storage would be 6 MB of nothing, so an untyped-in slot
/// BORROWS this one read-only block instead — and that choice is what
/// makes materializing SAFE AGAINST A RUNNING TRANSPORT.
///
/// The naive lazy form (`cells = &.{}`, allocate on the first
/// keystroke) publishes a slice by storing a POINTER and a LENGTH,
/// which the audio thread can read torn: new pointer + old length is
/// harmless, but OLD pointer + NEW length reads past a zero-length
/// slice. That is the one shape the ORDERS_CAP argument says a live
/// walk cannot survive. Borrowing instead means **both halves are
/// always valid and the length never changes** — an empty 64-row
/// pattern and its materialized twin are the same 4096 cells — so a
/// torn read yields silence or content and never garbage.
///
/// It is `const` on purpose: a write path that forgot to materialize
/// faults immediately in .rodata instead of silently smearing one
/// stray note across every empty pattern in the song.
pub const EMPTY_CELLS: [64 * MAX_CHANNELS]Cell = @splat(.{});

/// The borrowed block for a `rows`-tall empty pattern.
pub fn emptyCells(rows: u16) []Cell {
    const n = @min(@as(usize, rows) * MAX_CHANNELS, EMPTY_CELLS.len);
    // the cast is the read-only promise being kept by `live()`: nothing
    // may write through this, and `materializePattern` is the only road
    // off it.
    return @constCast(EMPTY_CELLS[0..n]);
}

pub const Pattern = struct {
    rows: u16,
    /// rows * 64, row-major: cells[row * 64 + chan]
    cells: []Cell,

    pub fn at(self: *const Pattern, row: usize, chan: usize) Cell {
        const i = row * MAX_CHANNELS + chan;
        return if (i < self.cells.len) self.cells[i] else .{};
    }

    /// Has anybody typed in here yet? `false` = the slot is addressable
    /// but its storage is still THE SHARED SILENCE (see EMPTY_CELLS).
    pub fn live(self: *const Pattern) bool {
        return self.cells.ptr != &EMPTY_CELLS;
    }

    /// THE SLOT LAW (M27): is this slot EMPTY — not "does it exist".
    /// schism's `csf_pattern_is_empty` exactly: no storage is empty, a
    /// non-default LENGTH is content in its own right (someone set it),
    /// and otherwise every cell must be blank. The writer has judged
    /// patterns this way since M1 (`patternEmpty(pat) and rows == 64`);
    /// this is that test, named, so the writer and the COUNT cannot
    /// drift apart.
    pub fn isBlank(self: *const Pattern) bool {
        if (!self.live()) return true; // the shared silence, by definition
        if (self.cells.len == 0) return true;
        if (self.rows != 64) return false;
        for (self.cells) |c| {
            if (!c.isEmpty()) return false;
        }
        return true;
    }
};

// -------------------------------------------------------------- sample
pub const SampleFlags = struct {
    has_data: bool = false,
    bits16: bool = false,
    stereo: bool = false,
    compressed: bool = false,
    it215: bool = false, // compression variant (cvt bit 2)
    loop: bool = false,
    sustain: bool = false,
    pingpong: bool = false,
    pingpong_sus: bool = false,
};

pub const Sample = struct {
    name: []const u8 = "",
    filename: []const u8 = "",
    global_vol: u8 = 64, // 0-64
    vol: u8 = 64, // default volume 0-64
    default_pan: u8 = 0, // bit7 = use pan
    flags: SampleFlags = .{},
    length: u32 = 0, // in sample frames
    loop_begin: u32 = 0,
    loop_end: u32 = 0,
    c5speed: u32 = 8363,
    sus_begin: u32 = 0,
    sus_end: u32 = 0,
    vib_speed: u8 = 0,
    vib_depth: u8 = 0,
    vib_rate: u8 = 0, // sweep
    vib_type: u8 = 0,
    channels: u8 = 1,
    /// interleaved i16 frames (8-bit sources are scaled <<8), len = length*channels
    data: []i16 = &.{},

    /// THE SLOT LAW (M27): schism's `csf_sample_is_empty`, field for
    /// field. `Sample{}`'s own defaults ARE this state, which is the
    /// invariant the pins hold: **blank() and isBlank() are twins**, so
    /// a slot that was never touched is never counted, and a slot that
    /// was touched always is.
    pub fn isBlank(self: *const Sample) bool {
        return self.data.len == 0 and
            self.length == 0 and
            nameIsBlank(self.name) and
            nameIsBlank(self.filename) and
            self.c5speed == 8363 and
            self.vol == 64 and
            self.global_vol == 64 and
            self.default_pan == 0 and
            !self.flags.loop and !self.flags.sustain and
            self.loop_begin == 0 and self.loop_end == 0 and
            self.sus_begin == 0 and self.sus_end == 0 and
            self.vib_speed == 0 and self.vib_depth == 0 and
            self.vib_rate == 0 and self.vib_type == 0;
    }
};

/// THE BLANK INSTRUMENT (M27) — `isBlank`'s exact twin, and schism's
/// own: the identity note map onto sample 0 (every key silent until the
/// map editor says otherwise) with IT's defaults everywhere else.
pub fn blankInstrument() Instrument {
    var ins = Instrument{};
    for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 0 };
    return ins;
}

/// IT pads its name fields with NULs and its editors with SPACES, so a
/// name is blank when nothing legible survives (`name_is_blank`).
pub fn nameIsBlank(s: []const u8) bool {
    for (s) |c| {
        if (c != 0 and c != ' ') return false;
    }
    return true;
}

// ---------------------------------------------------------- instrument
pub const Envelope = struct {
    pub const Node = struct { value: i8 = 0, tick: u16 = 0 };
    on: bool = false,
    loop: bool = false,
    sustain: bool = false,
    carry: bool = false,
    filter: bool = false, // pitch envelope doubles as filter env
    /// Born at 2, THE LOADER'S OWN FLOOR, so a fresh envelope is
    /// byte-identical to a loaded "no envelope" (two zero nodes, zero
    /// span — `envedit.degenerate`). At 0 the writer emitted a count
    /// the loader would silently floor, so a saved-then-reloaded
    /// module was no longer byte-stable (caught by the I.2d parked-
    /// instruments pin) — and `envTick` indexes `points[nodes - 1]`,
    /// which 0 underflows. The floor is canonical BY CONSTRUCTION;
    /// the loader's `@max(n, 2)` stays for foreign files.
    nodes: u8 = 2,
    loop_begin: u8 = 0,
    loop_end: u8 = 0,
    sus_begin: u8 = 0,
    sus_end: u8 = 0,
    points: [25]Node = @splat(.{}),

    /// Deterministic byte image for undo blobs. NOT a file layout (the
    /// writer has its own) and NOT @bitCast of the struct — Node has a
    /// padding byte, and padding garbage would make two equal envelopes
    /// compare unequal. flags, nodes, the four band indices, then
    /// 25 x {value, tick lo, tick hi}.
    pub const PACK_LEN: usize = 6 + 25 * 3;

    pub fn pack(self: *const Envelope) [PACK_LEN]u8 {
        var out: [PACK_LEN]u8 = undefined;
        out[0] = @as(u8, @intFromBool(self.on)) |
            @as(u8, @intFromBool(self.loop)) << 1 |
            @as(u8, @intFromBool(self.sustain)) << 2 |
            @as(u8, @intFromBool(self.carry)) << 3 |
            @as(u8, @intFromBool(self.filter)) << 4;
        out[1] = self.nodes;
        out[2] = self.loop_begin;
        out[3] = self.loop_end;
        out[4] = self.sus_begin;
        out[5] = self.sus_end;
        for (self.points, 0..) |p, i| {
            out[6 + i * 3] = @bitCast(p.value);
            out[7 + i * 3] = @intCast(p.tick & 0xFF);
            out[8 + i * 3] = @intCast(p.tick >> 8);
        }
        return out;
    }

    /// THE SLOT LAW (M27), the delicate half: an envelope is blank when
    /// it has no SHAPE and no flags. TWO node conventions are accepted
    /// and that is deliberate — ours is the loader's 2-node floor (two
    /// zero nodes, zero span: `envedit.degenerate`), schism's canonical
    /// blank is `ticks 0,100 / values dv,dv`. Refusing schism's would
    /// make a schism-saved song open here showing forty "used"
    /// instruments, which is the whole point of the count.
    pub fn isBlank(self: *const Envelope, dv: i8) bool {
        if (self.on or self.loop or self.sustain or self.carry or self.filter) return false;
        if (self.nodes != 2) return false;
        if (self.loop_begin != 0 or self.loop_end != 0) return false;
        if (self.sus_begin != 0 or self.sus_end != 0) return false;
        const p0 = self.points[0];
        const p1 = self.points[1];
        const ours = p0.tick == 0 and p0.value == 0 and p1.tick == 0 and p1.value == 0;
        const schism = p0.tick == 0 and p0.value == dv and p1.tick == 100 and p1.value == dv;
        return ours or schism;
    }

    pub fn unpack(bytes: []const u8) ?Envelope {
        if (bytes.len != PACK_LEN) return null;
        var env = Envelope{
            .on = bytes[0] & 1 != 0,
            .loop = bytes[0] & 2 != 0,
            .sustain = bytes[0] & 4 != 0,
            .carry = bytes[0] & 8 != 0,
            .filter = bytes[0] & 16 != 0,
            .nodes = @min(bytes[1], 25),
            .loop_begin = bytes[2],
            .loop_end = bytes[3],
            .sus_begin = bytes[4],
            .sus_end = bytes[5],
        };
        for (&env.points, 0..) |*p, i| {
            p.value = @bitCast(bytes[6 + i * 3]);
            p.tick = @as(u16, bytes[7 + i * 3]) | @as(u16, bytes[8 + i * 3]) << 8;
        }
        return env;
    }
};

pub const NoteMapEntry = struct { note: u8 = 0, sample: u8 = 0 };

pub const Instrument = struct {
    name: []const u8 = "",
    filename: []const u8 = "",
    nna: u8 = 0, // 0 cut, 1 continue, 2 off, 3 fade
    dct: u8 = 0, // 0 off, 1 note, 2 sample, 3 instrument
    dca: u8 = 0, // 0 cut, 1 off, 2 fade
    /// normalized: file value <<5 (2.x) / <<6 (1.x), like schism
    fadeout: u32 = 0,
    pps: i8 = 0, // pitch-pan separation
    ppc: u8 = 60, // pitch-pan center
    global_vol: u8 = 128, // 0-128
    default_pan: u8 = 32 | 128, // bit7 SET = don't use
    rand_vol: u8 = 0,
    rand_pan: u8 = 0,
    filter_cutoff: u8 = 0, // bit7 = enabled
    filter_resonance: u8 = 0,
    midi_chan: u8 = 0,
    midi_prog: u8 = 0,
    midi_bank: u16 = 0,
    /// note map: for played note n (0..119) -> {note to use (0..119), sample (1-based, 0=none)}
    note_map: [120]NoteMapEntry = @splat(.{}),
    vol_env: Envelope = .{},
    pan_env: Envelope = .{},
    pitch_env: Envelope = .{},

    /// THE SLOT LAW (M27): schism's `csf_instrument_is_empty`, with one
    /// deliberate widening. The note map's SAMPLE column must be all
    /// zero — **an instrument that names no sample cannot make a
    /// sound**, which is the honest test — while the NOTE column is
    /// accepted in either convention: the identity map schism and
    /// `appendInstrument` both write, or the all-zero map `Instrument{}`
    /// is born with. (VIII.2 makes the identity map the born state, so
    /// blank() and isBlank() are twins on our side too; the tolerance is
    /// for files, not for us.)
    pub fn isBlank(self: *const Instrument) bool {
        for (self.note_map, 0..) |e, n| {
            if (e.sample != 0) return false;
            if (e.note != 0 and e.note != @as(u8, @intCast(n))) return false;
        }
        return nameIsBlank(self.name) and nameIsBlank(self.filename) and
            self.nna == 0 and self.dct == 0 and self.dca == 0 and
            self.fadeout == 0 and
            self.pps == 0 and self.ppc == 60 and
            self.global_vol == 128 and
            self.default_pan == (32 | 128) and
            self.rand_vol == 0 and self.rand_pan == 0 and
            self.filter_cutoff == 0 and self.filter_resonance == 0 and
            self.midi_chan == 0 and
            // schism spells "no MIDI" as -1 and we spell it 0; both are
            // silent, and refusing theirs would mark every blank slot of
            // a schism-saved song as used (the same widening as the note
            // column above — tolerance for FILES, not for us: our own
            // writer round-trips 0 as 0, so the twin invariant holds).
            (self.midi_prog == 0 or self.midi_prog == 0xFF) and
            (self.midi_bank == 0 or self.midi_bank == 0xFFFF) and
            self.vol_env.isBlank(64) and
            self.pan_env.isBlank(32) and
            self.pitch_env.isBlank(32);
    }
};

// -------------------------------------------------------------- module

/// How many order positions the list can grow to. IT's own ceiling is
/// 256, and the buffer behind `orders` is allocated at FULL CAPACITY
/// once — so `orders.ptr` never moves and an insert or delete is a
/// memmove plus a length change.
///
/// That is what makes orderlist surgery safe against a RUNNING
/// transport without the device-stopped cycle: `incrementOrder` bounds-
/// checks every read against `orders.len` and re-reads the slice each
/// time it advances (once per pattern, not per sample), so the worst a
/// race can do is read one byte of the list a frame early or late. A
/// realloc, by contrast, could hand the audio thread a fat pointer that
/// is half old and half new — the one shape the walk cannot survive.
pub const ORDERS_CAP: usize = 256;

/// ... and the same trick for the PATTERN TABLE, for the same reason:
/// `patterns` is what the audio thread indexes to find the rows it is
/// about to play, so it must never move. 24 bytes a slot, so the whole
/// reservation is ~6 KB.
pub const PATTERNS_CAP: usize = 256;

/// The most rows one IT pattern can hold — the loader's own bound
/// (`rows > 256` is Corrupt), named so the editors can size a stack
/// buffer against the same number the format guarantees.
pub const ROWS_MAX: usize = 256;

/// THE SLOT LAW's pattern ADDRESS SPACE (M27): `$00-$FD`, because
/// `$FE` is `+++` and `$FF` is `---` in the orderlist, so those two
/// numbers can never name a pattern. The byte's own rail minus its two
/// reserved markers — the same argument that put the instrument cap at
/// `$FF`. Every one of these slots EXISTS from load; the ones nobody
/// typed in carry no cells (`Pattern.live`).
pub const PATTERNS_MAX: usize = 0xFE;

/// THE SLOT LAW's rack ADDRESS SPACES (M27), m64's ruling: `$FF`, the
/// ins byte's own rail. Not IT's 99 — that reads as `63` on a screen
/// where VII.1/VII.2 made every address hex, and VII.2 had already let
/// the pattern GRID name `$C8` while the RACK could not hold it.
pub const SAMPLES_MAX: usize = 0xFF;
pub const INSTRUMENTS_MAX: usize = 0xFF;

pub const Flags = struct {
    stereo: bool = false,
    vol0_mix: bool = false,
    instruments: bool = false, // instrument mode vs sample mode
    linear_slides: bool = false,
    old_effects: bool = false,
    compat_gxx: bool = false,
    midi_pitch: bool = false,
    embedded_midi: bool = false,
};

/// The embedded MIDI configuration block's size (ITTECH.TXT's header
/// Special bit 3; openmpt's MIDIMacroConfigData, schism's
/// it_read_midi_config): 9 + 16 + 128 strings of 32 bytes.
pub const MIDI_CFG_LEN: usize = (9 + 16 + 128) * 32;

pub const MidiMacroKind = enum { sfx, zxx };

/// ITMIDI.CFG — IT 2.14's own default table, which a file with no
/// embedded configuration plays under: only SF0 and Z80..Z8F carry
/// strings. Indexed like the block (9 global, 16 SFx, 128 Zxx); the
/// global strings are MIDI-out's and the player never sends them.
pub const default_midi_macros: [9 + 16 + 128][]const u8 = blk: {
    var tbl: [9 + 16 + 128][]const u8 = @splat("");
    tbl[9] = "F0F000z";
    for (0..16) |i| tbl[25 + i] = std.fmt.comptimePrint("F0F001{X:0>2}", .{i * 8});
    break :blk tbl;
};

pub const Module = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,

    name: []const u8 = "",
    cwtv: u16 = 0, // created-with tracker version
    cmwt: u16 = 0, // compatible-with version
    flags: Flags = .{},
    global_vol: u8 = 128, // 0-128
    mix_vol: u8 = 48, // 0-128
    speed: u8 = 6,
    tempo: u8 = 125,
    pan_sep: u8 = 128,
    pwd: u8 = 0,
    /// IT's `PHiligt` pair — the editor's row grid, saved with the tune
    /// (minor = the beat, major = the bar), and stored here VERBATIM:
    /// the loader used to skip both while the writer emitted a constant
    /// 4/16, which held byte-identity only because the corpus agrees.
    /// XII gave them a job — the mark ladder's rungs are this grid, so
    /// a tune written in 3 marks in 3 — but read them through
    /// `beatRows`/`barRows`, never raw: a file may carry 0.
    hilight_minor: u8 = 4,
    hilight_major: u8 = 16,
    chan_pan: [MAX_CHANNELS]u8 = @splat(32),
    chan_vol: [MAX_CHANNELS]u8 = @splat(64),
    orders: []u8 = &.{}, // 0xFE = skip (+++), 0xFF = end (---)
    /// The allocation behind `orders`, at ORDERS_CAP (or more, when a
    /// foreign file declared more). `orders` is always `orders_buf[0..n]`
    /// — see ORDERS_CAP for why the two are kept apart. Empty means the
    /// module was assembled by hand and cannot take structural edits.
    orders_buf: []u8 = &.{},
    patterns: []Pattern = &.{},
    /// The allocation behind `patterns` — see PATTERNS_CAP.
    patterns_buf: []Pattern = &.{},
    /// **THE DECLARED SPAN** — the file's `PatNum`, kept because the
    /// SLOT LAW cannot re-derive it. Every slot exists here (M27), so
    /// `patterns.len` is 256 for every song and says nothing about
    /// which of them the FILE had; an order byte at or past `PatNum`
    /// points at a pattern that is not in the file, and the transport
    /// has to be able to tell that from a pattern the file declared and
    /// left empty. 0 = a module assembled by hand — read it through
    /// `patternSpan()`, never raw.
    declared_patterns: usize = 0,
    samples: []Sample = &.{},
    instruments: []Instrument = &.{},
    message: []const u8 = "",
    /// THE EMBEDDED MIDI CONFIGURATION (s164, XXVII.e): the file's own
    /// macro table, `MIDI_CFG_LEN` raw bytes in ITMIDI.CFG's layout (9
    /// global, 16 SFx, 128 Zxx strings of 32), arena-owned; null = the
    /// file carried none and `midiMacro` answers IT's default table.
    midi_cfg: ?[]const u8 = null,

    /// The macro string `Zxx` sends (NUL-trimmed): `SFx` = the
    /// parameterized macro x (param < $80 rides the channel's selected
    /// one), `Zxx` = the fixed macro for param $80 + x. Without an
    /// embedded table this is ITMIDI.CFG, IT's own default: SF0 =
    /// `F0F000z`, Z80..Z8F = `F0F001` 00, 08 .. 78, everything else empty.
    pub fn midiMacro(self: *const Module, kind: MidiMacroKind, x: u8) []const u8 {
        const slot: usize = switch (kind) {
            .sfx => 9 + @as(usize, x & 0x0F),
            .zxx => 25 + @as(usize, x & 0x7F),
        };
        if (self.midi_cfg) |cfg| {
            const s = cfg[slot * 32 ..][0..32];
            return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse 31];
        }
        return default_midi_macros[slot];
    }

    pub fn deinit(self: *Module) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// The row grid the EDITOR draws and the mark ladder steps, with
    /// IT's own defaults standing in for a file that saved zeros. The
    /// stored bytes stay untouched so a resave is still byte-identical.
    pub fn beatRows(self: *const Module) u8 {
        return if (self.hilight_minor == 0) 4 else self.hilight_minor;
    }

    pub fn barRows(self: *const Module) u8 {
        return if (self.hilight_major == 0) 16 else self.hilight_major;
    }

    /// A fresh, saveable song, **the way Impulse Tracker opens** (M27
    /// ruling 3, VIII.4): sample mode, stereo + linear slides, every one
    /// of the `PATTERNS_MAX` slots addressable and empty, and **the
    /// ORDERLIST EMPTY** — one position holding `---`, which is
    /// schism's `memset(orderlist, ORDER_LAST)` said in our
    /// representation. Nothing is placed and nothing is materialized,
    /// because both are decisions and a fresh song has none: `N` on the
    /// song screen (IT's own "insert next pattern") is the one keypress
    /// that puts `00` there. Owned exactly like a loaded module (heap +
    /// arena, deinit destroys).
    pub fn createEmpty(gpa: std.mem.Allocator, name: []const u8) !*Module {
        const mod = try gpa.create(Module);
        errdefer gpa.destroy(mod);
        mod.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer mod.arena.deinit();
        const a = mod.arena.allocator();
        mod.name = try a.dupe(u8, name);
        mod.cwtv = 0x0214;
        mod.cmwt = 0x0200;
        mod.flags = .{ .stereo = true, .linear_slides = true };
        try mod.initOrders(&[_]u8{0xFF});
        try mod.initSamples(&.{});
        try mod.initInstruments(&.{});
        try mod.initPatterns(&.{});
        return mod;
    }

    /// A fresh song with pattern `00` PLACED and materialized: what every
    /// new song of the app is (XXXV.2), and a playable one-pattern
    /// fixture for the test roots, rather than the way the format
    /// opens. Saying
    /// which one you meant is the point: an arrangement is content.
    pub fn createSeeded(gpa: std.mem.Allocator, name: []const u8) !*Module {
        const mod = try createEmpty(gpa, name);
        errdefer mod.deinit();
        _ = mod.setOrders(&[_]u8{ 0, 0xFF });
        try mod.materializePattern(0);
        return mod;
    }

    /// Install the orderlist: a full-capacity arena buffer with `src`
    /// copied into its head. Every construction path goes through here
    /// so `orders.ptr == orders_buf.ptr` is true by construction rather
    /// than by everyone remembering (see ORDERS_CAP).
    pub fn initOrders(self: *Module, src: []const u8) !void {
        const a = self.arena.allocator();
        const cap = @max(ORDERS_CAP, src.len);
        const buf = try a.alloc(u8, cap);
        @memcpy(buf[0..src.len], src);
        @memset(buf[src.len..], 0xFF); // past the end reads as "song over"
        self.orders_buf = buf;
        self.orders = buf[0..src.len];
    }

    /// Install the SAMPLE table (M27): every one of `SAMPLES_MAX` slots
    /// exists, born blank, `src` copied into the head. A blank Sample is
    /// 80-odd bytes of defaults, so the whole reservation is ~24 KB and
    /// nothing about it is lazy — only PATTERNS are big enough to need
    /// the shared silence.
    pub fn initSamples(self: *Module, src: []const Sample) !void {
        const a = self.arena.allocator();
        const list = try a.alloc(Sample, @max(SAMPLES_MAX, src.len));
        @memcpy(list[0..src.len], src);
        @memset(list[src.len..], Sample{});
        self.samples = list;
    }

    /// ... and the INSTRUMENT table. A blank I## carries the identity
    /// note map onto sample 0 — schism's blank, and `isBlank`'s twin.
    pub fn initInstruments(self: *Module, src: []const Instrument) !void {
        const a = self.arena.allocator();
        const list = try a.alloc(Instrument, @max(INSTRUMENTS_MAX, src.len));
        @memcpy(list[0..src.len], src);
        @memset(list[src.len..], blankInstrument());
        self.instruments = list;
    }

    /// Install the pattern table (M27): **every slot exists.** `src` is
    /// copied into the head and the rest are born as empty 64-row
    /// patterns with no storage, so `patterns.len` is `PATTERNS_MAX`
    /// from the moment a module exists and nothing ever "creates" a
    /// pattern — the number was always there.
    pub fn initPatterns(self: *Module, src: []const Pattern) !void {
        const a = self.arena.allocator();
        const cap = @max(PATTERNS_CAP, src.len);
        const buf = try a.alloc(Pattern, cap);
        @memcpy(buf[0..src.len], src);
        @memset(buf[src.len..], Pattern{ .rows = 64, .cells = emptyCells(64) });
        self.patterns_buf = buf;
        self.patterns = buf[0..@max(PATTERNS_MAX, src.len)];
    }

    /// Pay for a slot's storage the first time somebody types in it
    /// (M27). Idempotent, and the ONLY road from "addressable" to
    /// "live". Module surgery — the audio thread reads `cells`, so this
    /// runs with the graph torn down or before the slot can be reached
    /// by the transport (an empty pattern reads as empty either way,
    /// which is why `Pattern.at` guards rather than trusting callers).
    pub fn materializePattern(self: *Module, idx: usize) !void {
        if (idx >= self.patterns.len) return error.BadPattern;
        const pat = &self.patterns[idx];
        if (pat.live()) return;
        const rows: u16 = if (pat.rows == 0) 64 else pat.rows;
        const a = self.arena.allocator();
        const cells = try a.alloc(Cell, @as(usize, rows) * MAX_CHANNELS);
        @memset(cells, .{});
        // SAME LENGTH as the block it replaces, so the publish is a
        // pointer swap the audio thread cannot read into trouble.
        pat.cells = cells;
        pat.rows = rows;
    }

    /// Room for one more position. False means the list is at its cap,
    /// or the module was assembled without an orders buffer.
    pub fn ordersCanGrow(self: *const Module) bool {
        return self.orders.len < self.orders_buf.len;
    }

    /// Push `val` in at `idx`, sliding the tail down. The audio thread
    /// may be walking the list: the memmove lands FIRST and the length
    /// grows LAST, so a racing read sees either the old list or the new
    /// one and never a half-written tail past a stale end.
    pub fn insertOrder(self: *Module, idx: usize, val: u8) bool {
        if (idx > self.orders.len or !self.ordersCanGrow()) return false;
        const n = self.orders.len;
        std.mem.copyBackwards(u8, self.orders_buf[idx + 1 .. n + 1], self.orders_buf[idx..n]);
        self.orders_buf[idx] = val;
        self.orders = self.orders_buf[0 .. n + 1];
        return true;
    }

    /// Pull the entry at `idx` out, sliding the tail up. Here the LENGTH
    /// shrinks first — the mirror of insert's order, and for the same
    /// reason: the walk must never index past the live end.
    pub fn deleteOrder(self: *Module, idx: usize) bool {
        const n = self.orders.len;
        if (idx >= n or n <= 1 or self.orders_buf.len == 0) return false;
        self.orders = self.orders_buf[0 .. n - 1];
        std.mem.copyForwards(u8, self.orders_buf[idx .. n - 1], self.orders_buf[idx + 1 .. n]);
        self.orders_buf[n - 1] = 0xFF;
        return true;
    }

    /// Replace the whole list (undo's structural record restoring a
    /// snapshot). Same ordering rules as insert/delete: grow the length
    /// last, shrink it first.
    pub fn setOrders(self: *Module, src: []const u8) bool {
        if (src.len == 0 or src.len > self.orders_buf.len) return false;
        if (src.len < self.orders.len) self.orders = self.orders_buf[0..src.len];
        @memcpy(self.orders_buf[0..src.len], src);
        self.orders = self.orders_buf[0..src.len];
        return true;
    }

    /// Append PCM as a new sample slot (module surgery — only call with
    /// the audio graph torn down). Returns the 1-based sample number.
    /// THE SLOT LAW (M27): nothing is created, so this FILLS THE FIRST
    /// BLANK SLOT and hands back its 1-based number. `error.NoFreeSlot`
    /// means all `SAMPLES_MAX` of them hold something — the ceiling is
    /// the address space now, not a list length.
    ///
    /// No array surgery any more: the table never moves, so nothing
    /// below it is renumbered and no reference anywhere changes meaning.
    pub fn firstBlankSample(self: *const Module) ?usize {
        for (self.samples, 0..) |*s, i| {
            if (s.isBlank()) return i;
        }
        return null;
    }

    pub fn firstBlankInstrument(self: *const Module) ?usize {
        for (self.instruments, 0..) |*ins, i| {
            if (ins.isBlank()) return i;
        }
        return null;
    }

    pub fn appendSample(
        self: *Module,
        name_str: []const u8,
        filename: []const u8,
        rate: u32,
        channels: u8,
        frames: []const i16,
    ) !u8 {
        return self.appendSampleAt(null, name_str, filename, rate, channels, frames);
    }

    /// ... and the same with a NAMED destination (VIII.3b): the detail
    /// pane's per-slot [LOAD] puts a `.wav` in the slot the cursor
    /// stands on, whatever it held before. `null` keeps the first-blank
    /// rule every other add road follows.
    pub fn appendSampleAt(
        self: *Module,
        at: ?usize,
        name_str: []const u8,
        filename: []const u8,
        rate: u32,
        channels: u8,
        frames: []const i16,
    ) !u8 {
        if (channels == 0 or channels > 2 or frames.len % channels != 0 or frames.len == 0)
            return error.BadSample;
        const idx = if (at) |a2|
            (if (a2 < self.samples.len) a2 else return error.BadSample)
        else
            self.firstBlankSample() orelse return error.TooManySamples;
        const a = self.arena.allocator();
        self.samples[idx] = .{
            .name = try a.dupe(u8, name_str),
            .filename = try a.dupe(u8, filename),
            .flags = .{ .has_data = true, .bits16 = true, .stereo = channels == 2 },
            .length = @intCast(frames.len / channels),
            .c5speed = rate,
            .channels = channels,
            .data = try a.dupe(i16, frames),
        };
        return @intCast(idx + 1);
    }

    /// Append a blank instrument (module surgery — audio graph torn
    /// down, since instrumentFor reads the slice). Identity note map
    /// onto the given 1-based sample (0 = every key silent until the
    /// map editor says otherwise); IT defaults everywhere else.
    /// Returns the 1-based I## number.
    pub fn appendInstrument(self: *Module, name_str: []const u8, sample: u8) !u8 {
        const idx = self.firstBlankInstrument() orelse return error.TooManyInstruments;
        const a = self.arena.allocator();
        var ins = blankInstrument();
        ins.name = try a.dupe(u8, name_str);
        for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = sample };
        self.instruments[idx] = ins;
        return @intCast(idx + 1);
    }

    /// Another I## carrying the same settings, map and envelopes (same
    /// surgery rules). Returns the new 1-based number.
    pub fn duplicateInstrument(self: *Module, idx: usize) !u8 {
        if (idx >= self.instruments.len) return error.BadInstrument;
        const dst = self.firstBlankInstrument() orelse return error.TooManyInstruments;
        try self.importInstrumentAt(dst, &self.instruments[idx]);
        return @intCast(dst + 1);
    }

    /// An instrument copied INTO slot `idx`, whatever it held — every
    /// field by value, name and filename re-duped into THIS arena (the
    /// source may be another module, or a clipboard that frees its copy
    /// on the next ALT+C). `duplicateInstrument` delegates here, so the
    /// two roads cannot drift (s46's rule for samples, one list over).
    ///
    /// The NOTE MAP lands as given: what its sample numbers name in this
    /// module is the caller's business — XXXII's paste rewrites them to
    /// where the samples it brought landed, before it calls this. `src`
    /// may point into `self.instruments`; it is read out before the
    /// write. Graph torn down (instrumentFor reads the slice).
    pub fn importInstrumentAt(self: *Module, idx: usize, src: *const Instrument) !void {
        if (idx >= self.instruments.len) return error.BadInstrument;
        const a = self.arena.allocator();
        var copy = src.*;
        copy.name = try a.dupe(u8, src.name);
        copy.filename = try a.dupe(u8, src.filename);
        self.instruments[idx] = copy;
    }

    /// Another slot carrying the same PCM and the same settings (module
    /// surgery — only call with the audio graph torn down, since voices
    /// point INTO the sample slice). Returns the new 1-based number.
    pub fn duplicateSample(self: *Module, idx: usize) !u8 {
        if (idx >= self.samples.len) return error.BadSample;
        return self.importSample(&self.samples[idx]);
    }

    /// THE IMPORT's sample primitive (V.3): copy a Sample in from
    /// ANOTHER module's slot, verbatim. A sample REFERENCES NOTHING —
    /// tuning, both loops, the auto-vibrato and the two volumes are all
    /// inside the struct — so "verbatim" is the whole of the transfer,
    /// and everything the copy must not share with the source (name,
    /// filename, PCM) is re-duped into THIS arena, because the source's
    /// dies with the picker that lent it.
    ///
    /// `src` may point into `self.samples` (that is `duplicateSample`):
    /// it is read out BEFORE the list grows, so the aliasing is safe.
    /// Same surgery rules as every sibling here — graph torn down.
    /// Returns the new 1-based number. V.4's note map will call this
    /// once per sample an instrument names.
    pub fn importSample(self: *Module, src: *const Sample) !u8 {
        return self.importSampleAt(null, src);
    }

    /// ... and the same with a NAMED destination (XXXII THE INSTRUMENT
    /// CLIPBOARD): ALT+P puts a sample in the slot the cursor stands on,
    /// blank or not. `null` keeps the first-blank rule — the
    /// `appendSample`/`appendSampleAt` pair, one road over.
    pub fn importSampleAt(self: *Module, at: ?usize, src: *const Sample) !u8 {
        const dst = if (at) |a2|
            (if (a2 < self.samples.len) a2 else return error.BadSample)
        else
            self.firstBlankSample() orelse return error.TooManySamples;
        const a = self.arena.allocator();
        var copy = src.*;
        copy.name = try a.dupe(u8, src.name);
        copy.filename = try a.dupe(u8, src.filename);
        copy.data = try a.dupe(i16, src.data);
        self.samples[dst] = copy;
        return @intCast(dst + 1);
    }

    /// THE SLOT LAW's delete (M27): **CLEAR, not remove.** The slot goes
    /// back to blank and stays exactly where it is, so no reference
    /// anywhere changes meaning and nothing below it is renumbered —
    /// which is the whole reason m64 asked for this block. The object
    /// that left is the undo record; `setSample` puts it back verbatim
    /// (its name/filename/PCM still point into this arena, which never
    /// frees, so what comes back IS what went away).
    ///
    /// Same surgery rules as before — the audio thread reads `data`, so
    /// callers run this inside the device-stopped cycle.
    pub fn clearSample(self: *Module, idx: usize) !void {
        if (idx >= self.samples.len) return error.BadSample;
        self.samples[idx] = .{};
    }

    pub fn setSample(self: *Module, idx: usize, s: Sample) !void {
        if (idx >= self.samples.len) return error.BadSample;
        self.samples[idx] = s;
    }

    pub fn clearInstrument(self: *Module, idx: usize) !void {
        if (idx >= self.instruments.len) return error.BadInstrument;
        self.instruments[idx] = blankInstrument();
    }

    pub fn setInstrument(self: *Module, idx: usize, ins: Instrument) !void {
        if (idx >= self.instruments.len) return error.BadInstrument;
        self.instruments[idx] = ins;
    }

    /// Resize a pattern in place (module surgery — audio graph torn
    /// down). Rows beyond the new length are dropped; new rows arrive
    /// empty. The old cell slice stays in the arena until deinit.
    pub fn resizePattern(self: *Module, idx: usize, rows: u16) !void {
        if (idx >= self.patterns.len or rows == 0) return error.BadPattern;
        const pat = &self.patterns[idx];
        if (pat.rows == rows) return;
        // M27: setting a length is somebody's decision, so it MATERIALIZES
        // the slot — that is the whole difference between "the default 64"
        // and "I chose 32", and `isBlank` reads it as content.
        const a = self.arena.allocator();
        if (!pat.live()) {
            const fresh = try a.alloc(Cell, @as(usize, rows) * MAX_CHANNELS);
            @memset(fresh, .{});
            pat.* = .{ .rows = rows, .cells = fresh };
            return;
        }
        const cells = try a.alloc(Cell, @as(usize, rows) * MAX_CHANNELS);
        @memset(cells, .{});
        const keep: usize = @min(pat.rows, rows);
        @memcpy(
            cells[0 .. keep * MAX_CHANNELS],
            pat.cells[0 .. keep * MAX_CHANNELS],
        );
        pat.* = .{ .rows = rows, .cells = cells };
    }

    // ------------------------------------------------ THE SAVED COUNTS
    //
    // THE SLOT LAW's second half (M27): **the count is a save-time
    // derivation.** Every slot exists; how many the FILE declares is the
    // highest non-blank one, walked down from the top — schism's
    // `csf_get_num_*`, which is why a tracker can hold 255 slots and
    // still write a 12 KB song. Nothing above the writer calls these.

    pub fn sampleCount(self: *const Module) usize {
        var n = self.samples.len;
        while (n > 0 and self.samples[n - 1].isBlank()) n -= 1;
        return n;
    }

    pub fn instrumentCount(self: *const Module) usize {
        var n = self.instruments.len;
        while (n > 0 and self.instruments[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// Floored at 1: a song with no patterns has nowhere to put a note,
    /// and schism floors it the same way (`csf_get_num_patterns`).
    pub fn patternCount(self: *const Module) usize {
        var n = self.patterns.len;
        while (n > 1 and self.patterns[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// **HOW MANY PATTERN SLOTS THIS SONG HAS** — the range an order
    /// byte must land inside to name a pattern at all (XXV / C5a): the
    /// file's own `PatNum`, or the highest MATERIALIZED slot, whichever
    /// reaches further. *The file says what it declared; `live()` says
    /// what you paid for.* Floored at 1, like `patternCount()`.
    ///
    /// Both halves were measured and neither alone is enough.
    /// `local/trance/deep in space.it` declares 90 patterns and its 90th
    /// is EMPTY — openmpt plays it as 64 empty rows and an order names
    /// it — so a CONTENT count is too small; and the first keystroke in
    /// a fresh slot must make that slot playable at once (M27:
    /// `materializePattern` is what pays for it, and it runs BEFORE the
    /// cell lands), so `PatNum` is too small too. `live()` rather than
    /// `isBlank()` for that second half: a slot you have been into is
    /// yours whether or not you have typed in it yet, and the whole walk
    /// is then pointer comparisons — this is read on the audio thread.
    ///
    /// A module assembled by hand (a test fixture, a synthesized page)
    /// declares nothing and materializes everything, so its span is its
    /// whole table, which is the only answer that can be right for it.
    pub fn patternSpan(self: *const Module) usize {
        var n = self.patterns.len;
        while (n > 0 and !self.patterns[n - 1].live()) n -= 1;
        return @max(self.declared_patterns, @max(n, 1));
    }

    /// Highest channel with any pattern content, +1 — or **null when
    /// the song has none at all**, which is a different answer from
    /// "four" and the one a fresh session needs (IX.1): an empty module
    /// has no width to derive, so the caller supplies one instead of
    /// inheriting a floor that was only ever meant to keep a one-channel
    /// tune from drawing one column.
    pub fn contentChannels(self: *const Module) ?usize {
        return self.contentChannelsBelow(MAX_CHANNELS);
    }

    /// The same walk over channels `0..limit` only. The PCM width of a
    /// duet is measured with this: a SID column, a DUST column or a
    /// DUSK column keeps its cells in the `.it` too, at the channel it
    /// stands on (40+ for DUSK, 48+ for DUST, 52+ for a chip), and an
    /// unbounded walk counted them as PCM content — a four-channel song
    /// with one DUSK slot armed opened at "40 PCM columns", the cap,
    /// while its dump twin said four.
    pub fn contentChannelsBelow(self: *const Module, limit: usize) ?usize {
        var max_chan: usize = 0;
        var any = false;
        const stop = @min(limit, MAX_CHANNELS);
        for (self.patterns) |*pat| {
            if (!pat.live()) continue; // M27: most slots are addressable, not typed in
            var row: usize = 0;
            while (row < pat.rows) : (row += 1) {
                var chan: usize = 0;
                while (chan < stop) : (chan += 1) {
                    if (!pat.at(row, chan).isEmpty()) {
                        any = true;
                        if (chan > max_chan) max_chan = chan;
                    }
                }
            }
        }
        return if (any) max_chan + 1 else null;
    }

    /// Highest channel with any pattern content, +1 (min 4, max 64).
    pub fn usedChannels(self: *const Module) usize {
        return @max(self.contentChannels() orelse 0, MIN_CHANNELS);
    }

    /// Does this one channel hold anything, anywhere in the song? The
    /// per-channel form of the same walk — what the bounce's stem list
    /// ticks off and what tells a narrowed grid whether the columns it
    /// stopped drawing are still making noise (IX.3).
    pub fn channelHasCells(self: *const Module, chan: usize) bool {
        if (chan >= MAX_CHANNELS) return false;
        for (self.patterns) |*p| {
            if (!p.live()) continue; // M27
            var r: usize = 0;
            while (r < p.rows) : (r += 1) {
                if (!p.at(r, chan).isEmpty()) return true;
            }
        }
        return false;
    }

    /// ... and how many channels from `from` up to (not including) `to`
    /// hold notes. A narrowed IT CHANNELS parks columns without muting
    /// them — the player has never read the count — so this is what the
    /// receipt and the project screen say out loud (IX.3).
    pub fn channelsWithCells(self: *const Module, from: usize, to: usize) usize {
        var n: usize = 0;
        var c: usize = from;
        while (c < @min(to, MAX_CHANNELS)) : (c += 1) {
            if (self.channelHasCells(c)) n += 1;
        }
        return n;
    }
};

// ------------------------------------------------------ display helpers

const NOTE_NAMES = "C-C#D-D#E-F-F#G-G#A-A#B-";

/// note must be != 0; returns 3 chars into out.
pub fn noteText(note: u8, out: *[3]u8) []const u8 {
    switch (note) {
        NOTE_OFF => out.* = "===".*,
        NOTE_CUT => out.* = "^^^".*,
        NOTE_FADE => out.* = "~~~".*,
        1...120 => {
            const n = note - 1;
            const semi = @as(usize, n % 12);
            out[0] = NOTE_NAMES[semi * 2];
            out[1] = NOTE_NAMES[semi * 2 + 1];
            out[2] = '0' + @as(u8, @intCast(n / 12));
        },
        else => out.* = "???".*,
    }
    return out;
}

/// volcmd must be != .none; returns 3 chars into out.
pub fn volText(volcmd: VolCmd, param: u8, out: *[3]u8) []const u8 {
    const letter: u8 = switch (volcmd) {
        .none => ' ',
        .vol => 'v',
        .pan => 'p',
        .fine_vol_up => 'a',
        .fine_vol_down => 'b',
        .vol_slide_up => 'c',
        .vol_slide_down => 'd',
        .porta_down => 'e',
        .porta_up => 'f',
        .tone_porta => 'g',
        .vibrato => 'h',
    };
    out[0] = letter;
    out[1] = '0' + @as(u8, @intCast(@min(param, 99) / 10));
    out[2] = '0' + @as(u8, @intCast(param % 10));
    return out;
}

/// M33 — DUET'S OWN SENDS, and why they are declared in the .it
/// format's own file: they are `.it` effect bytes, stored in `.it`
/// cells, and this is where an effect byte learns how to spell itself.
///
/// **THE SPACE PAST `Z`, AND WHAT IS ACTUALLY FREE IN IT.** The effect
/// field is masked `& 0x1f` by every loader (ours at `loader.zig`,
/// schism's at `fmt/it.c`), so the alphabet is 31 bytes and `A..Z`
/// spends 26. Five are left, and MEASUREMENT — not the spec — decided
/// which are ours (`openmpt123 --render`, one file per byte, RMS held
/// against an untouched reference):
///
///   `$1B`             inert at every parameter        -> OURS
///   `$1E` `$1F`       inert when they were chosen     -> OURS
///                     (libopenmpt 0.8.9 plays them as a FINE TUNE on a
///                     sounding channel: `c`/`d` detune a melody there,
///                     accepted, GOTCHAS and SETTLED)
///   `$1C`             OpenMPT's `\` smooth MIDI macro  -> taken
///   `$1D`             a LIVE command over there: `$28`
///                     dips the channel and `$64` SILENCES it -> taken
///
/// schism drops all five (`csf_import_s3m_effect`'s `default:`), but
/// OpenMPT is what most people would open a `.it` in, and a DUET file
/// that mutes a channel elsewhere is not a trade worth making.
///
/// **SO THREE BYTES CARRY FOUR SENDS.** An amount is 0..100, which is
/// SEVEN bits — so the parameter's bit 7 is free, and it picks which
/// of a PAIR the cell means. `$1B` is `a`/`b`, `$1E` is `c`/`d`, and
/// `$1F` stays in reserve for whatever M33 grows. The user never sees
/// the bit: the grid draws four letters and the amount, exactly as if
/// there were four commands (the SW-in-IT dialect's own precedent —
/// display and storage have never been the same thing there either).
pub const DUET_SEND_FX = [2]u8{ 0x1B, 0x1E };

/// The parameter's bit 7: clear = the FIRST of the pair (a, c), set =
/// the second (b, d). Bits 0-6 are the amount.
pub const DUET_SEND_PAIR: u8 = 0x80;
pub const DUET_SEND_VAL: u8 = 0x7F;

/// What they SPELL: the console's own send rows, lowercased so a glance
/// never reads one as IT's `Axx`-`Dxx` (the grid paints them in their
/// own colour for the same reason).
pub const DUET_SEND_LETTERS = "abcd";

/// Which of the four a cell is, if any — the byte NAMES THE PAIR and
/// the parameter picks the half, so both are needed to answer.
pub fn duetSendIndex(fx: u8, param: u8) ?u8 {
    for (DUET_SEND_FX, 0..) |b, i| {
        if (b == fx)
            return @intCast(i * 2 + @intFromBool(param & DUET_SEND_PAIR != 0));
    }
    return null;
}

/// The amount a send parameter carries, railed at the 0..100 the
/// console shows.
pub fn duetSendAmount(param: u8) u8 {
    return @min(param & DUET_SEND_VAL, 100);
}

/// fx must be != 0; returns 3 chars into out ("A08" style).
pub fn fxText(fx: u8, param: u8, out: *[3]u8) []const u8 {
    const HEX = "0123456789ABCDEF";
    if (duetSendIndex(fx, param)) |i| {
        // the pair bit is STORAGE, never a digit: the cell shows the
        // letter and the amount, the way it was typed
        const v = duetSendAmount(param);
        out[0] = DUET_SEND_LETTERS[i];
        out[1] = HEX[v >> 4];
        out[2] = HEX[v & 15];
        return out;
    }
    out[0] = if (fx >= 1 and fx <= 26) 'A' + fx - 1 else '?';
    out[1] = HEX[param >> 4];
    out[2] = HEX[param & 15];
    return out;
}

// ------------------------------------------------------------------ tests

test "M33: the sends spell themselves, and dodge the two taken bytes" {
    var b: [3]u8 = undefined;
    // the pair bit picks the letter and never shows up as a digit
    try std.testing.expectEqualStrings("a28", fxText(DUET_SEND_FX[0], 0x28, &b));
    try std.testing.expectEqualStrings("b28", fxText(DUET_SEND_FX[0], 0xA8, &b));
    try std.testing.expectEqualStrings("c00", fxText(DUET_SEND_FX[1], 0, &b));
    try std.testing.expectEqualStrings("d64", fxText(DUET_SEND_FX[1], 0xE4, &b));
    try std.testing.expectEqual(@as(u8, 0), duetSendIndex(DUET_SEND_FX[0], 0x28).?);
    try std.testing.expectEqual(@as(u8, 3), duetSendIndex(DUET_SEND_FX[1], 0xE4).?);
    try std.testing.expectEqual(@as(u8, 100), duetSendAmount(0xFF)); // the rail
    // the alphabet is untouched, and the two TAKEN bytes stay unspelled:
    // $1C is OpenMPT's smooth MIDI macro, $1D a live command there
    try std.testing.expectEqualStrings("Z80", fxText(26, 0x80, &b));
    try std.testing.expectEqualStrings("?00", fxText(0x1C, 0, &b));
    try std.testing.expectEqualStrings("?64", fxText(0x1D, 0x64, &b));
    try std.testing.expect(duetSendIndex(0x1C, 0) == null);
    try std.testing.expect(duetSendIndex(0x1D, 0) == null);
    for (DUET_SEND_FX) |f| {
        try std.testing.expect(f > 26); // past Z, every one of them
        try std.testing.expect(f <= 0x1F); // ... and inside the & 0x1f window
        try std.testing.expect(f != 0x1C and f != 0x1D);
    }
}

const t = std.testing;

// THE INVARIANT the live orderlist editor rests on: the buffer is
// allocated once at capacity, so no structural edit ever moves the
// pointer the audio thread is walking.
test "orderlist: insert and delete never move the buffer" {
    const m = try Module.createSeeded(t.allocator, "t");
    defer m.deinit();
    const base = m.orders.ptr;
    try t.expectEqual(ORDERS_CAP, m.orders_buf.len);
    try t.expectEqualSlices(u8, &.{ 0, 0xFF }, m.orders);

    try t.expect(m.insertOrder(1, 3));
    try t.expectEqualSlices(u8, &.{ 0, 3, 0xFF }, m.orders);
    try t.expect(m.insertOrder(0, 9));
    try t.expectEqualSlices(u8, &.{ 9, 0, 3, 0xFF }, m.orders);
    try t.expect(m.deleteOrder(1));
    try t.expectEqualSlices(u8, &.{ 9, 3, 0xFF }, m.orders);
    try t.expectEqual(base, m.orders.ptr); // ... the whole point

    // appending at the end is a legal index
    try t.expect(m.insertOrder(m.orders.len, 7));
    try t.expectEqualSlices(u8, &.{ 9, 3, 0xFF, 7 }, m.orders);
    try t.expect(!m.insertOrder(99, 1)); // past the end is not

    // the last position never goes: an empty orderlist is not a song
    while (m.orders.len > 1) _ = m.deleteOrder(0);
    try t.expect(!m.deleteOrder(0));
    try t.expectEqual(@as(usize, 1), m.orders.len);
}

test "envelope pack/unpack: a deterministic round trip, padding-free" {
    var env = Envelope{
        .on = true,
        .sustain = true,
        .nodes = 3,
        .sus_begin = 1,
        .sus_end = 2,
    };
    env.points[0] = .{ .tick = 0, .value = 64 };
    env.points[1] = .{ .tick = 300, .value = -32 };
    env.points[2] = .{ .tick = 9999, .value = 0 };
    const img = env.pack();
    const back = Envelope.unpack(&img).?;
    try t.expectEqual(env, back);
    // determinism: the same VALUE gives the same BYTES (no padding noise)
    var twin = back;
    twin.points[1].value = -32;
    try t.expectEqualSlices(u8, &img, &twin.pack());
    try t.expectEqual(@as(?Envelope, null), Envelope.unpack(img[0..10]));
}

test "orderlist: the cap holds, and setOrders restores a whole list" {
    const m = try Module.createEmpty(t.allocator, "t");
    defer m.deinit();
    while (m.ordersCanGrow()) try t.expect(m.insertOrder(0, 1));
    try t.expectEqual(ORDERS_CAP, m.orders.len);
    try t.expect(!m.insertOrder(0, 1)); // full: refused, not resized
    try t.expectEqual(ORDERS_CAP, m.orders_buf.len);

    try t.expect(m.setOrders(&.{ 4, 5, 0xFF }));
    try t.expectEqualSlices(u8, &.{ 4, 5, 0xFF }, m.orders);
    try t.expect(!m.setOrders(&.{})); // nothing is not a list
}

// ------------------------------------------------- THE SLOT LAW (M27)
//
// THE TWINS INVARIANT, and the only genuinely new logic the law needs:
// **`blank()` and `isBlank()` must be exact twins.** A slot nobody has
// touched must never be counted, and a slot somebody HAS touched must
// always be — otherwise the saved count disagrees with the screen, and
// the disagreement only shows up as a lost instrument after a reload.

test "slot law: a virgin Sample is blank, and any touch un-blanks it" {
    const virgin = Sample{};
    try t.expect(virgin.isBlank());

    // one field at a time — each is somebody's decision, so each counts
    var s = virgin;
    s.name = "kick";
    try t.expect(!s.isBlank());
    s = virgin;
    s.c5speed = 44100;
    try t.expect(!s.isBlank());
    s = virgin;
    s.vol = 32;
    try t.expect(!s.isBlank());
    s = virgin;
    s.flags.loop = true;
    try t.expect(!s.isBlank());
    s = virgin;
    s.vib_depth = 4;
    try t.expect(!s.isBlank());

    // amber.it's LINER NOTES: a named slot with no PCM is CONTENT —
    // somebody typed that name — which is why the trim leaves the
    // corpus alone (schism agrees: `name_is_blank`).
    s = virgin;
    s.name = "  greetings to  ";
    try t.expect(!s.isBlank());
    // ... but IT's NUL/space padding is not a name
    s.name = "    ";
    try t.expect(s.isBlank());
}

test "slot law: a virgin Instrument is blank in BOTH note-map conventions" {
    const virgin = Instrument{};
    try t.expect(virgin.isBlank()); // the all-zero map

    var ins = virgin; // ... and the identity map schism writes
    for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 0 };
    try t.expect(ins.isBlank());

    // a map that NAMES a sample is content, even with nothing else set
    ins.note_map[60].sample = 1;
    try t.expect(!ins.isBlank());

    ins = virgin;
    ins.vol_env.on = true;
    try t.expect(!ins.isBlank());
    ins = virgin;
    ins.fadeout = 96;
    try t.expect(!ins.isBlank());
    ins = virgin;
    ins.nna = 2;
    try t.expect(!ins.isBlank());
    ins = virgin;
    ins.filter_cutoff = 0x80;
    try t.expect(!ins.isBlank());
}

test "slot law: schism's blank envelope and its -1 MIDI read as blank here" {
    var ins = Instrument{};
    // schism's canonical blank envelopes: ticks 0,100 / values dv,dv
    ins.vol_env.points[0] = .{ .tick = 0, .value = 64 };
    ins.vol_env.points[1] = .{ .tick = 100, .value = 64 };
    ins.pan_env.points[0] = .{ .tick = 0, .value = 32 };
    ins.pan_env.points[1] = .{ .tick = 100, .value = 32 };
    ins.pitch_env.points[0] = .{ .tick = 0, .value = 32 };
    ins.pitch_env.points[1] = .{ .tick = 100, .value = 32 };
    ins.midi_prog = 0xFF; // schism spells "none" as -1
    ins.midi_bank = 0xFFFF;
    try t.expect(ins.isBlank());

    // a SHAPE is a shape in either convention
    ins.vol_env.points[1] = .{ .tick = 100, .value = 0 };
    try t.expect(!ins.isBlank());
}

// VIII.4 — THE WAY THE FORMAT OPENS. A fresh IT song places nothing and
// materializes nothing: schism's `memset(orderlist, ORDER_LAST)` in our
// representation, one position holding `---`. The SEEDED twin is the
// fixture form, and the difference between them is exactly one decision.
test "VIII.4: a fresh song opens with an EMPTY orderlist and no live pattern" {
    const m = try Module.createEmpty(t.allocator, "new");
    defer m.deinit();
    try t.expectEqualSlices(u8, &.{0xFF}, m.orders);
    try t.expectEqual(ORDERS_CAP, m.orders_buf.len); // ... still editable
    try t.expectEqual(PATTERNS_MAX, m.patterns.len); // every address exists
    for (m.patterns) |*p| {
        try t.expect(!p.live()); // nobody has typed anywhere
        try t.expect(p.isBlank());
        try t.expectEqual(@as(u16, 64), p.rows);
    }
    // ... and the file still declares ONE pattern, because that is
    // schism's own floor (`csf_get_num_patterns` never returns 0) — an
    // IT song has a pattern 00 whether or not anything placed it
    try t.expectEqual(@as(usize, 1), m.patternCount());
    try t.expectEqual(@as(usize, 0), m.sampleCount());
    try t.expectEqual(@as(usize, 0), m.instrumentCount());

    // and `N` on the song screen — insert the lowest unplaced pattern ON
    // the END mark — is the ONE keypress back to the pre-VIII.4 shape
    try t.expect(m.insertOrder(0, 0));
    try t.expectEqualSlices(u8, &.{ 0, 0xFF }, m.orders);

    const seeded = try Module.createSeeded(t.allocator, "fixture");
    defer seeded.deinit();
    try t.expectEqualSlices(u8, &.{ 0, 0xFF }, seeded.orders);
    try t.expect(seeded.patterns[0].live());
    try t.expect(seeded.patterns[0].isBlank()); // live, and still empty
    try t.expect(!seeded.patterns[1].live());
}

test "contentChannels: no content is NULL, not four (IX.1)" {
    const m = try Module.createSeeded(t.allocator, "t");
    defer m.deinit();

    // an empty song has no width to derive — which is a different fact
    // from "four", and the one a fresh session needs to tell apart
    try t.expectEqual(@as(?usize, null), m.contentChannels());
    try t.expectEqual(MIN_CHANNELS, m.usedChannels()); // ... and the floor still holds

    m.patterns[0].cells[0 * MAX_CHANNELS + 0] = .{ .note = 61 };
    try t.expectEqual(@as(?usize, 1), m.contentChannels());
    try t.expectEqual(MIN_CHANNELS, m.usedChannels()); // one column still draws four

    m.patterns[0].cells[3 * MAX_CHANNELS + 9] = .{ .note = 61 };
    try t.expectEqual(@as(?usize, 10), m.contentChannels());
    try t.expectEqual(@as(usize, 10), m.usedChannels());

    // a DUSK column's cells live in the .it at its home (40+): the
    // PCM width is measured BELOW the rig's cap, so they do not count
    m.patterns[0].cells[5 * MAX_CHANNELS + 41] = .{ .note = 61 };
    try t.expectEqual(@as(?usize, 42), m.contentChannels());
    try t.expectEqual(@as(?usize, 10), m.contentChannelsBelow(40));
    try t.expectEqual(@as(?usize, 42), m.contentChannelsBelow(48));
    // ... and a song whose only cells sit above the cap has no PCM width
    m.patterns[0].cells[0 * MAX_CHANNELS + 0] = .{};
    m.patterns[0].cells[3 * MAX_CHANNELS + 9] = .{};
    try t.expectEqual(@as(?usize, null), m.contentChannelsBelow(40));
}

test "slot law: the counts walk down from the top, and patterns floor at 1" {
    const m = try Module.createSeeded(t.allocator, "t");
    defer m.deinit();

    // createSeeded: one placed+materialized empty pattern, nothing else
    try t.expectEqual(@as(usize, 0), m.sampleCount());
    try t.expectEqual(@as(usize, 0), m.instrumentCount());
    try t.expectEqual(@as(usize, 1), m.patternCount()); // the floor

    _ = try m.appendSample("a", "", 8363, 1, &[_]i16{ 1, 2, 3 });
    _ = try m.appendSample("", "", 8363, 1, &[_]i16{ 4, 5, 6 });
    try t.expectEqual(@as(usize, 2), m.sampleCount());
    // blanking the TOP one drops the count; blanking a middle one does not
    m.samples[1] = .{};
    try t.expectEqual(@as(usize, 1), m.sampleCount());
    m.samples[0] = .{};
    try t.expectEqual(@as(usize, 0), m.sampleCount());

    // EVERY pattern number exists from birth (M27) — nothing is created
    try t.expectEqual(PATTERNS_MAX, m.patterns.len);
    try t.expect(!m.patterns[2].live()); // ... but only slot 0 is paid for
    try t.expectEqual(@as(usize, 1), m.patternCount()); // all of them empty

    try m.materializePattern(2);
    m.patterns[2].cells[0] = .{ .note = 61, .ins = 1 };
    try t.expectEqual(@as(usize, 3), m.patternCount()); // ... the sparse table

    // a RESIZED pattern is content even with nothing in it (schism's rule)
    m.patterns[2].cells[0] = .{};
    try t.expectEqual(@as(usize, 1), m.patternCount());
    try m.resizePattern(0x20, 32); // straight to a slot nobody visited
    try t.expectEqual(@as(usize, 0x21), m.patternCount());

    // and the shared silence is SHARED: two untouched slots, one block
    try t.expectEqual(m.patterns[5].cells.ptr, m.patterns[9].cells.ptr);
}

test "C5a patternSpan: the file's PatNum, or the highest slot you paid for" {
    const m = try Module.createEmpty(t.allocator, "span");
    defer m.deinit();

    // a fresh song declares nothing and has materialized nothing, so
    // the floor is the whole answer: pattern 00 and no further
    try t.expectEqual(@as(usize, 0), m.declared_patterns);
    try t.expectEqual(@as(usize, 1), m.patternSpan());

    // THE FILE'S HALF. `green azid.it`'s shape: 49 patterns declared,
    // orders reaching 49/149/194. Those three name nothing.
    m.declared_patterns = 49;
    try t.expectEqual(@as(usize, 49), m.patternSpan());

    // ... and a DECLARED slot that is EMPTY is still inside it —
    // `deep in space.it` is 90 patterns whose 90th holds nothing and
    // an order names it, so `patternCount()` alone is too small
    m.declared_patterns = 90;
    try t.expectEqual(@as(usize, 1), m.patternCount());
    try t.expectEqual(@as(usize, 90), m.patternSpan());

    // THE CONTENT'S HALF, and it is `live()` not `isBlank()`: the first
    // keystroke in a slot the file never had pays for that slot
    // BEFORE the cell lands (M27's materializePattern), and the span
    // has to move on the payment or the order would be skipped for one
    // keypress. Slot 0x95 = 149, one of `green azid`'s own three.
    try m.materializePattern(149);
    try t.expectEqual(@as(usize, 1), m.patternCount()); // still nothing in it
    try t.expectEqual(@as(usize, 150), m.patternSpan()); // ... and still playable
    m.patterns[149].cells[0] = .{ .note = 61, .ins = 1 };
    try t.expectEqual(@as(usize, 150), m.patternCount());
    try t.expectEqual(@as(usize, 150), m.patternSpan()); // the two agree now

    // the file's half never shrinks under the content's
    m.declared_patterns = 200;
    try t.expectEqual(@as(usize, 200), m.patternSpan());
}

test "slot law: an add fills the first blank, and a NAMED slot overrides it" {
    const gpa = std.testing.allocator;
    const m = try Module.createEmpty(gpa, "slots");
    defer m.deinit();
    const pcm = [_]i16{ 0, 1, -1, 0 };

    // the default road: the first blank slot, so P01 then P02
    try std.testing.expectEqual(@as(u8, 1), try m.appendSample("a", "a.wav", 8000, 1, &pcm));
    try std.testing.expectEqual(@as(u8, 2), try m.appendSample("b", "b.wav", 8000, 1, &pcm));
    // CLEAR P01 and the next add goes back INTO it — P02 never moves
    try m.clearSample(0);
    try std.testing.expectEqual(@as(u8, 1), try m.appendSample("c", "c.wav", 8000, 1, &pcm));
    try std.testing.expectEqualStrings("b", m.samples[1].name);

    // THE PER-SLOT LOAD (VIII.3b): a named destination overwrites the
    // slot the user is standing on, blank or not
    try std.testing.expectEqual(@as(u8, 2), try m.appendSampleAt(1, "d", "d.wav", 8000, 1, &pcm));
    try std.testing.expectEqualStrings("d", m.samples[1].name);
    try std.testing.expectEqualStrings("c", m.samples[0].name); // untouched
    // ... and it refuses an address that does not exist
    try std.testing.expectError(
        error.BadSample,
        m.appendSampleAt(SAMPLES_MAX, "x", "x.wav", 8000, 1, &pcm),
    );
    try std.testing.expectEqual(@as(usize, 2), m.sampleCount());
}

test "XXXII: a copy lands IN a named slot, whole, and owns its bytes" {
    const gpa = std.testing.allocator;
    const m = try Module.createEmpty(gpa, "dst");
    defer m.deinit();
    const pcm = [_]i16{ 0, 100, -100, 0 };
    _ = try m.appendSample("old", "old.wav", 8000, 1, &pcm);

    // a source that dies before the copy is used (the clipboard's case)
    var pcm_src = [_]i16{ 7, 8, 9, 10, 11, 12 };
    var name_src = "fresh".*;
    var src = Sample{
        .name = &name_src,
        .filename = "fresh.wav",
        .length = 6,
        .c5speed = 22050,
        .vol = 40,
        .loop_begin = 2,
        .loop_end = 6,
        .flags = .{ .has_data = true, .bits16 = true, .loop = true },
        .data = &pcm_src,
    };
    // the NAMED slot is overwritten, occupied or not; the null road
    // still takes the first blank
    try std.testing.expectEqual(@as(u8, 1), try m.importSampleAt(0, &src));
    try std.testing.expectEqual(@as(u8, 2), try m.importSampleAt(null, &src));
    try std.testing.expectError(error.BadSample, m.importSampleAt(SAMPLES_MAX, &src));
    @memset(&pcm_src, 0);
    name_src[0] = 'X';
    const got = &m.samples[0];
    try std.testing.expectEqualStrings("fresh", got.name);
    try std.testing.expectEqualSlices(i16, &.{ 7, 8, 9, 10, 11, 12 }, got.data);
    try std.testing.expectEqual(@as(u32, 22050), got.c5speed);
    try std.testing.expect(got.flags.loop and got.loop_end == 6 and got.vol == 40);

    // the instrument twin: every field, the map AS GIVEN, the name owned
    var ins = blankInstrument();
    var iname = "lead".*;
    ins.name = &iname;
    ins.nna = 3;
    ins.fadeout = 512;
    ins.note_map[60] = .{ .note = 60, .sample = 2 };
    try m.importInstrumentAt(4, &ins);
    iname[0] = 'X';
    try std.testing.expectEqualStrings("lead", m.instruments[4].name);
    try std.testing.expect(m.instruments[4].nna == 3 and m.instruments[4].fadeout == 512);
    try std.testing.expectEqual(@as(u8, 2), m.instruments[4].note_map[60].sample);
    try std.testing.expectError(error.BadInstrument, m.importInstrumentAt(INSTRUMENTS_MAX, &ins));
    // duplicateInstrument rides the same road into the first blank
    try std.testing.expectEqual(@as(u8, 1), try m.duplicateInstrument(4));
    try std.testing.expectEqualStrings("lead", m.instruments[0].name);
    try std.testing.expect(m.instruments[0].name.ptr != m.instruments[4].name.ptr);
}
