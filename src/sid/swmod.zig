//! SID-Wizard module (.swm) loader.
//!
//! Byte-exact port of SWMconvert.c's ProcessSWMver1(): the file is
//! parsed BACKWARDS from EOF because every element trails its size
//! byte. Layout (after a 2-byte C64 load address):
//!
//!   64-byte header ("SWM1", frame speed, counts, tuning, author)
//!   sequences    each: data bytes + 1 size byte     (subtunes x 3)
//!   patterns     each: (size-1) data bytes + size byte + row-count
//!   instruments  each: identical to .swi bodies (swinst.parseBody)
//!   chord table  packed, chords separated by $7E/$7F
//!   tempo table  packed, programs end with a bit7-set byte
//!   funktempos   2 bytes per subtune [left, right]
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

/// The raw 64-byte header of a fresh module, corpus-shaped: "SWM1",
/// fspeed 1, highlight 4, the two obsolete bytes = 1, mute/solo all
/// $FF, default pattern length 64, counts zeroed (the writer patches
/// them), driver 0 (normal), tuning 0 (440 Hz PAL), author spaces.
pub const HEADER_TEMPLATE: [64]u8 = blk: {
    var h: [64]u8 = @splat(0);
    @memcpy(h[0..4], "SWM1");
    h[OFF_FSPEED] = 1;
    h[OFF_HILI] = 4;
    h[6] = 1; // obsolete pair — 1,1 in every SW 1.97 file
    h[7] = 1;
    h[8] = 0xFF; // mute/solo per channel: all on
    h[9] = 0xFF;
    h[10] = 0xFF;
    h[OFF_DEFPLEN] = 64;
    for (h[OFF_AUTHOR..64]) |*b| b.* = ' ';
    break :blk h;
};

pub const SwModule = struct {
    allocator: std.mem.Allocator,
    header: Header,
    /// C64 PRG load address (file bytes 0-1) — varies per file; kept
    /// for byte-identical round trips. $204C = SW 1.97's default.
    load_addr: [2]u8 = .{ 0x4C, 0x20 },
    /// The file's 64-byte header verbatim (unknown/obsolete offsets
    /// preserved); the writer re-emits it with counts+typed fields
    /// patched. Hand-built modules start from the template.
    raw_header: [64]u8 = HEADER_TEMPLATE,
    /// Per-track orderlists: sequences[subtune * 3 + track].
    sequences: [][]u8,
    patterns: []Pattern, // patterns[0] = pattern number 1
    instruments: []swinst.SwInstrument, // [0] = instrument number 1
    chords: []u8, // packed chord table (0-based copy)
    chord_bases: [MAX_CHORDS]u8, // chord number -> offset into chords
    tempo_table: []u8, // packed tempo programs
    tempo_prog_bases: [64]u8, // program number -> offset
    subtune_tempos: [][2]u8, // [left, right] per subtune

    pub fn subtuneCount(self: *const SwModule) usize {
        return self.sequences.len / 3;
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

// header offsets relative to the "SWM1" magic (SWM-spec.src)
const OFF_FSPEED = 4;
const OFF_HILI = 5;
const OFF_DEFPLEN = 11;
const OFF_SEQAMOUNT = 12;
const OFF_PATAMOUNT = 13;
const OFF_INSAMOUNT = 14;
const OFF_CHORDLEN = 15;
const OFF_TEMPOLEN = 16;
const OFF_DRIVER = 19;
const OFF_TUNING = 20;
const OFF_AUTHOR = 24;
const HEADER_SIZE = 64;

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
    if (bytes.len < 2 + HEADER_SIZE + 4) return LoadError.TooShort;
    const m = bytes[2..]; // skip C64 load address
    if (!std.mem.eql(u8, m[0..4], "SWM1")) return LoadError.BadMagic;

    const seq_amount: usize = m[OFF_SEQAMOUNT];
    const pat_amount: usize = m[OFF_PATAMOUNT];
    const ins_amount: usize = m[OFF_INSAMOUNT];
    const chord_len: usize = m[OFF_CHORDLEN];
    const tempo_len: usize = m[OFF_TEMPOLEN];
    const subtunes: usize = if (seq_amount != 0) (seq_amount - 1) / 3 + 1 else 1;
    if (seq_amount == 0 or seq_amount % 3 != 0 or subtunes > MAX_SUBTUNES)
        return LoadError.BadCounts;
    if (pat_amount == 0 or pat_amount > 0x7F) return LoadError.BadCounts;

    const mod = try allocator.create(SwModule);
    errdefer allocator.destroy(mod);
    mod.* = .{
        .allocator = allocator,
        .load_addr = .{ bytes[0], bytes[1] },
        .raw_header = m[0..HEADER_SIZE].*,
        .header = .{
            .fspeed = @max(m[OFF_FSPEED], 1),
            .highlight = m[OFF_HILI],
            .default_pattern_len = m[OFF_DEFPLEN],
            .driver_type = m[OFF_DRIVER],
            .tuning_type = m[OFF_TUNING],
            .author = m[OFF_AUTHOR..][0..40].*,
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

    // cursor should now sit at the end of the 64-byte header
    if (cur.pos != HEADER_SIZE) {
        // tolerate slack (some files carry padding) but not underrun
        if (cur.pos < HEADER_SIZE) return LoadError.Truncated;
    }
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

test "corpus: every vendored .swm loads with sane structure" {
    const gpa = std.testing.allocator;
    var dir = try std.fs.cwd().openDir("tests/corpus/swm", .{ .iterate = true });
    defer dir.close();
    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swm")) continue;
        const bytes = try dir.readFileAlloc(gpa, e.name, 1 << 20);
        defer gpa.free(bytes);
        const mod = load(gpa, bytes) catch |err| {
            std.debug.print("FAILED to load {s}: {}\n", .{ e.name, err });
            return err;
        };
        defer mod.deinit();
        try std.testing.expect(mod.header.fspeed >= 1 and mod.header.fspeed <= 8);
        try std.testing.expect(mod.patterns.len > 0);
        try std.testing.expect(mod.sequences.len % 3 == 0);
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
    try std.testing.expectEqual(@as(usize, 7), count);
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
