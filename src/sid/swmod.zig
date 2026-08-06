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
//! Spec: docs/RESEARCH-SIDWIZARD.md. SID-Wizard is WTF-licensed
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
    driver_type: u8, // info only (light/medium/normal/extra/bare/demo)
    tuning_type: u8, // 0 = 440 Hz PAL (only one we implement for now)
    author: [40]u8,
};

pub const Pattern = struct {
    /// Decoded rows — the pattern's truth. The transport plays exactly
    /// these (the byte stream's $FF terminator == rows_data.len); the
    /// file's row-count byte below is display metadata and matches
    /// rows_data.len in every valid file.
    rows_data: []Row,
    /// Row-count byte from the file (the C64 editor's pattern length).
    rows: u8,

    pub fn rowAt(self: *const Pattern, i: usize) Row {
        return if (i < self.rows_data.len) self.rows_data[i] else .{};
    }
};

/// The raw header of a fresh n-chip module, corpus-shaped: the magic,
/// fspeed 1, highlight 4, mute/solo all $FF (one byte per channel),
/// default pattern length 64, counts zeroed (the writer patches them),
/// driver 0 (normal), tuning 0 (440 Hz PAL), author spaces. Bytes past
/// `layout.size` stay zero and are never written.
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
    chord_bases: [MAX_CHORDS]u8, // chord number -> offset into chords
    tempo_table: []u8, // packed tempo programs
    tempo_prog_bases: [64]u8, // program number -> offset
    subtune_tempos: [][2]u8, // [left, right] per subtune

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

    pub fn deinit(self: *SwModule) void {
        const a = self.allocator;
        for (self.sequences) |s| a.free(s);
        a.free(self.sequences);
        for (self.patterns) |p| a.free(p.rows_data);
        a.free(self.patterns);
        a.free(self.instruments);
        a.free(self.chords);
        a.free(self.tempo_table);
        a.free(self.subtune_tempos);
        a.destroy(self);
    }
};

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
    };
    // (errdefer of individual arrays handled by deinit-on-error below)
    errdefer {
        const a = allocator;
        for (mod.sequences) |s| a.free(s);
        if (mod.sequences.len > 0) a.free(mod.sequences);
        for (mod.patterns) |p| a.free(p.rows_data);
        if (mod.patterns.len > 0) a.free(mod.patterns);
        if (mod.instruments.len > 0) a.free(mod.instruments);
        if (mod.chords.len > 0) a.free(mod.chords);
        if (mod.tempo_table.len > 0) a.free(mod.tempo_table);
        if (mod.subtune_tempos.len > 0) a.free(mod.subtune_tempos);
    }

    var cur = Cursor{ .data = m, .pos = m.len };

    // A. subtune funktempos (2 per subtune, last subtune at EOF)
    {
        const tempos = try allocator.alloc([2]u8, subtunes);
        mod.subtune_tempos = tempos;
        var i: usize = subtunes;
        while (i > 0) {
            i -= 1;
            tempos[i][1] = try cur.take();
            tempos[i][0] = try cur.take();
        }
    }

    // B. tempo table (packed tempo programs)
    {
        const raw = try cur.takeSlice(tempo_len);
        mod.tempo_table = try allocator.dupe(u8, raw);
        // program n starts after the (n-1)th bit7-terminated entry;
        // program numbering matches Big-FX $12/$15 parameters (1-based,
        // slot 0 = start of table)
        var prog: usize = 0;
        var idx: u8 = 0;
        mod.tempo_prog_bases[0] = 0;
        for (mod.tempo_table, 0..) |b, k| {
            if (b & 0x80 != 0 and prog + 1 < mod.tempo_prog_bases.len and k + 1 < mod.tempo_table.len) {
                prog += 1;
                idx = @intCast(k + 1);
                mod.tempo_prog_bases[prog] = idx;
            }
        }
    }

    // C. chord table
    {
        const raw = try cur.takeSlice(chord_len);
        mod.chords = try allocator.dupe(u8, raw);
        // chord number n (1-based) starts after the (n-1)th $7E/$7F
        var chord: usize = 1;
        mod.chord_bases[1] = 0;
        for (mod.chords, 0..) |b, k| {
            if ((b == 0x7E or b == 0x7F) and chord + 1 < MAX_CHORDS and k + 1 < mod.chords.len) {
                chord += 1;
                mod.chord_bases[chord] = @intCast(k + 1);
            }
        }
    }

    // D. instruments (backwards; each = body incl. size byte + 8-char name)
    {
        const insts = try allocator.alloc(swinst.SwInstrument, ins_amount);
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
        const pats = try allocator.alloc(Pattern, pat_amount);
        for (pats) |*p| p.* = .{ .rows_data = &.{}, .rows = 0 };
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
            errdefer rl.deinit(allocator);
            var it = RowIter{ .data = data };
            while (it.next()) |r| try rl.append(allocator, r);
            pats[i] = .{ .rows_data = try rl.toOwnedSlice(allocator), .rows = rows };
        }
    }

    // F. sequences (backwards: size byte, then size bytes)
    {
        const seqs = try allocator.alloc([]u8, seq_amount);
        for (seqs) |*s| s.* = &.{};
        mod.sequences = seqs;
        var i: usize = seq_amount;
        while (i > 0) {
            i -= 1;
            const size = try cur.take();
            const raw = try cur.takeSlice(size);
            seqs[i] = try allocator.dupe(u8, raw);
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

pub const SeqEntry = union(enum) {
    pattern: u8, // $01..$7F ($00 plays as pattern 1)
    transpose: i8, // $80..$9F, $90 = original
    volume: u8, // $A0..$AF, 0..15
    tempo: u8, // $B0..$EF, 0..63 ($B0 = sentinel no-op)
    separator: u8, // $F0..$FD — SID-Wizard's visual rule, a NOP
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
            0x00...0x7F => .{ .pattern = b },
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

/// SW note text: note 1 = C-1 ... note $60 = B-8; FX values get symbols.
pub fn noteText(note: u8, buf: *[3]u8) []const u8 {
    if (note == 0) return "";
    if (note >= 0x60) {
        const s: []const u8 = switch (note) {
            0x60...0x6F => "vib", // vibrato amplitude FX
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

// ---------------------------------------------------------------- tests

/// A corpus file's extension is one of the four formats (and names the
/// chip count — the same claim as the magic's fourth byte, which is why
/// the tests cross-check them).
pub fn isModuleName(name: []const u8) bool {
    for (&LAYOUTS) |*l| {
        if (std.mem.endsWith(u8, name, l.ext)) return true;
    }
    return false;
}

test "corpus: every vendored module loads with sane structure" {
    const gpa = std.testing.allocator;
    var dir = try std.fs.cwd().openDir("tests/corpus/swm", .{ .iterate = true });
    defer dir.close();
    var count: usize = 0;
    var chips_seen: [MAX_CHIPS]usize = @splat(0);
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file or !isModuleName(e.name)) continue;
        const bytes = try dir.readFileAlloc(gpa, e.name, 1 << 20);
        defer gpa.free(bytes);
        const mod = load(gpa, bytes) catch |err| {
            std.debug.print("FAILED to load {s}: {}\n", .{ e.name, err });
            return err;
        };
        defer mod.deinit();
        // the extension and the magic's fourth byte agree
        try std.testing.expect(std.mem.endsWith(u8, e.name, mod.layout.ext));
        chips_seen[mod.chips() - 1] += 1;
        try std.testing.expect(mod.header.fspeed >= 1 and mod.header.fspeed <= 8);
        try std.testing.expect(mod.patterns.len > 0);
        try std.testing.expect(mod.sequences.len % mod.tracks() == 0);
        // one orderlist per track per subtune, and at least one subtune
        try std.testing.expectEqual(
            mod.sequences.len,
            mod.subtuneCount() * mod.tracks(),
        );
        try std.testing.expect(mod.subtuneCount() >= 1);
        for (mod.patterns) |p| {
            // the decoded stream and the file's row-count byte agree —
            // the invariant that makes rows_data the transport's truth
            // (the byte-walk ended at the $FF exactly where the row
            // count says; a mismatch would mean padded/cut playback)
            try std.testing.expectEqual(@as(usize, p.rows), p.rows_data.len);
        }
        for (mod.sequences) |s| try std.testing.expect(s.len > 0);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 11), count);
    // all four formats are represented: 7 x 1SID, 2 x 2SID, 3SID, 4SID
    try std.testing.expectEqual([MAX_CHIPS]usize{ 7, 2, 1, 1 }, chips_seen);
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
    try std.testing.expectEqual(@as(usize, 73), mod.patterns.len);
    try std.testing.expectEqual(@as(usize, 11), mod.instruments.len);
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
        try std.testing.expectEqual(c.pats, mod.patterns.len);
        try std.testing.expectEqual(c.ins, mod.instruments.len);
        try std.testing.expectEqual(@as(u8, 4), mod.header.highlight);
        try std.testing.expectEqual(@as(u8, 64), mod.header.default_pattern_len);
        try std.testing.expect(std.mem.startsWith(u8, authorTrim(&mod.header), "HERMIT"));
    }
}

test "demo-example decodes to the researched values" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20);
    defer gpa.free(bytes);
    const mod = try load(gpa, bytes);
    defer mod.deinit();

    try std.testing.expectEqual(@as(u8, 2), mod.header.fspeed); // 2x multispeed
    try std.testing.expectEqual(@as(usize, 1), mod.subtuneCount());
    try std.testing.expectEqual(@as(usize, 3), mod.patterns.len);
    try std.testing.expectEqual(@as(usize, 6), mod.instruments.len);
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
