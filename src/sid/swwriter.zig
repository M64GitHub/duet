//! SID-Wizard module writer — the inverse of swmod.load, all four
//! formats (.swm/.sws/.swt/.swq, 1 to 4 chips).
//!
//! Emits the on-disk layout in forward order (the file the loader
//! parses BACKWARDS from EOF, every element trailing its size byte):
//!
//!   2-byte C64 load address
//!   header (raw_header verbatim, counts + typed fields patched at the
//!           offsets swmod.Layout names for this chip count)
//!   sequences    each: data bytes + 1 size byte
//!   patterns     each: packed data + size byte (= DEPACKED length incl.
//!                the $FF terminator slot) + row-count byte
//!   instruments  each: data[0..size] + size byte + 8-char name
//!   chord table · tempo table · funktempo pairs (2 per subtune)
//!
//! Pattern rows re-encode to the variable-length stream (note ·
//! note|$80,ins · note|$80,ins|$80,fx · +val when fx<$20), then runs
//! of empty rows pack as a literal $00 followed by $7X NOP-RLE bytes
//! ($7X = X+2 empty rows, chunked greedily, an odd trailing row as a
//! literal $00). A $7X only reads as RLE when the preceding file byte
//! is $00 or another $7X — the leading literal $00 guarantees it, and
//! within valid data a literal $70-$77 can only sit at ins/fx/val
//! positions, always preceded by a bit7-set or big-FX byte, so the
//! packing is unambiguous (note bytes $70-$77 are the reserved range;
//! this writer refuses them).
//!
//! Round-trip contract (pinned by the corpus test, and verified
//! byte-identical over all 143 SW 1.97 module files — 132 .swm, 4
//! .sws, 6 .swt, 1 .swq): write(load(f)) == f, and load(write(m))
//! reproduces a hand-built module field for field. Enforced limits:
//! pattern stream <= 249 bytes / 248 rows (SWM-spec.src), <= 127
//! patterns, <= 32 subtunes x the format's track count.
//!
//! SID-Wizard is WTF-licensed (Hermit / Mihaly Horvath) — with credit.

const std = @import("std");
const swmod = @import("swmod.zig");
const swinst = @import("swinst.zig");

pub const Error = error{
    OutOfMemory,
    PatternTooBig, // encoded stream would exceed 249 bytes or 248 rows
    UnencodableRow, // note byte >= $80 or in the reserved $70-$77 range
    SequenceTooLong, // orderlist over the size byte's 255 bytes
    TooManyPatterns, // over the orderlist's $7F pattern-number space
    TooManySequences, // over 32 subtunes x 3 tracks
    TableTooLong, // chord/tempo table over the header's u8 length
};

/// Limits the writer enforces. Patterns keep SWM-spec.src's 249/248
/// (the C64 editor's pattern buffer — an oversized pattern would
/// corrupt real SID-Wizard, and none of the 88 swept SW saves breaks
/// it). Sequences are only capped by their size byte: the spec's 126
/// is an editor courtesy that Hermit's own profugos.swm exceeds.
pub const MAX_PATTERN_BYTES = 249; // depacked stream incl. terminator
pub const MAX_PATTERN_ROWS = 248;
pub const MAX_SEQ_BYTES = 255;

pub fn write(gpa: std.mem.Allocator, mod: *const swmod.SwModule) Error![]u8 {
    return writeUpTo(gpa, mod, MAX_PATTERN_BYTES);
}

/// The same for a reader that is not SID-Wizard's editor. `pattern_bytes` is the longest stream
/// it takes, 255 at most, what the size byte can say. SID-Maker takes them all.
pub fn writeUpTo(gpa: std.mem.Allocator, mod: *const swmod.SwModule, pattern_bytes: u8) Error![]u8 {
    const lay = mod.layout;
    const tracks = lay.tracks();
    if (mod.patterns.len == 0 or mod.patternCount() > 0x7F)
        return Error.TooManyPatterns;
    if (mod.sequences.len == 0 or mod.sequences.len % tracks != 0 or
        mod.sequences.len > tracks * swmod.MAX_SUBTUNES)
        return Error.TooManySequences;
    if (mod.chords.len > 255 or mod.tempo_table.len > 255)
        return Error.TableTooLong;

    // THE SLOT LAW (M27): the header's counts are DERIVED — the highest
    // non-blank slot, floored by what the orderlists and instruments
    // actually reference. In memory the bank and the table run to their
    // caps; the file declares only what somebody filled.
    const n_pat = mod.patternCount();
    const n_ins = mod.instrumentCount();
    const n_chord = mod.chordsSavedLen();

    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);

    // ---------------------------------------------- load address + header
    // Everything the loader typed goes back through the layout's own
    // offsets; everything it did not (the mute/solo block, the SID
    // address IDs, the obsolete bytes) rides along in raw_header.
    try out.appendSlice(gpa, &mod.load_addr);
    var hdr = mod.raw_header;
    @memcpy(hdr[0..4], lay.magic);
    hdr[lay.fspeed] = mod.header.fspeed;
    hdr[lay.hili] = mod.header.highlight;
    hdr[lay.defplen] = mod.header.default_pattern_len;
    hdr[lay.seqamo] = @intCast(mod.sequences.len);
    hdr[lay.patamo] = @intCast(n_pat);
    hdr[lay.insamo] = @intCast(n_ins);
    hdr[lay.chordlen] = @intCast(n_chord);
    hdr[lay.tempolen] = @intCast(mod.tempo_table.len);
    hdr[lay.driver] = mod.header.driver_type;
    hdr[lay.tuning] = mod.header.tuning_type;
    @memcpy(hdr[lay.author..][0..40], &mod.header.author);
    try out.appendSlice(gpa, hdr[0..lay.size]);

    // ------------------------------------------------------ sequences
    for (mod.sequences) |seq| {
        if (seq.len > MAX_SEQ_BYTES) return Error.SequenceTooLong;
        try out.appendSlice(gpa, seq);
        try out.append(gpa, @intCast(seq.len));
    }

    // ------------------------------------------------------- patterns
    // THE SLOT LAW (M27): a pattern inside the saved count may be
    // UNMATERIALIZED — an empty phrase somebody PLACED in an orderlist
    // but never typed in. It still has a length (`Pattern.len`), and
    // SID-Wizard's own file has an empty block of exactly that many
    // rows there, so the writer reads it through a shared all-empty
    // view rather than the slot's (absent) storage.
    const EMPTY_ROWS = [_]swmod.Row{.{}} ** swmod.ROWS_CAP;
    for (mod.patterns[0..n_pat]) |*p| {
        const rows_view: []const swmod.Row = if (p.live())
            p.rows_data
        else
            EMPTY_ROWS[0..@min(p.len(), swmod.ROWS_CAP)];
        if (rows_view.len > MAX_PATTERN_ROWS) return Error.PatternTooBig;
        var stream_len: usize = 1; // the terminator slot
        var i: usize = 0;
        while (i < rows_view.len) {
            const r = rows_view[i];
            if (r.note == 0 and r.ins == 0 and r.fx == 0) {
                var run: usize = 1;
                while (i + run < rows_view.len and
                    rowEmpty(rows_view[i + run])) run += 1;
                stream_len += run;
                i += run;
                // The loader's RLE gate is position-blind: a $7X is
                // packed NOPs whenever the PRECEDING file byte is $00
                // or $7X. SW's own saver leads a run with a literal $00
                // UNLESS the last emitted byte is already $00 — even a
                // big-FX value byte $00 counts (banditradio) — but a
                // literal $70-$77 at an fx/ins position does NOT
                // (clear-sky). Both encodings decode identically; we
                // mirror the saver's choice for byte-identical round
                // trips. Pattern blocks never follow a $00 boundary
                // byte (size/row-count bytes are >= 1), so block
                // starts always lead with the literal.
                const last: u8 = if (out.items.len > 0) out.items[out.items.len - 1] else 0xFF;
                if (last != 0x00) {
                    try out.append(gpa, 0x00);
                    run -= 1;
                }
                while (run >= 2) {
                    // CLAUDE.md gotcha: @min with a comptime bound
                    // range-narrows — annotate before arithmetic
                    const k: usize = @min(run, 9);
                    try out.append(gpa, @intCast(0x70 + k - 2));
                    run -= k;
                }
                if (run == 1) try out.append(gpa, 0x00);
            } else {
                if (r.note >= 0x80 or (r.note >= 0x70 and r.note <= 0x77))
                    return Error.UnencodableRow;
                stream_len += try emitRow(gpa, &out, r);
                i += 1;
            }
        }
        if (stream_len > pattern_bytes) return Error.PatternTooBig;
        try out.append(gpa, @intCast(stream_len)); // size byte (replaces $FF)
        try out.append(gpa, @intCast(rows_view.len));
    }

    // ---------------------------------------------------- instruments
    for (mod.instruments[0..n_ins]) |*inst| {
        try out.appendSlice(gpa, inst.data[0..inst.size]);
        try out.append(gpa, inst.size); // sits where the $FF terminator was
        try out.appendSlice(gpa, &inst.name);
    }

    // ------------------------------------- chord + tempo + funktempos
    try out.appendSlice(gpa, mod.chords[0..n_chord]);
    try out.appendSlice(gpa, mod.tempo_table);
    for (mod.subtune_tempos) |pair| {
        try out.append(gpa, pair[0]);
        try out.append(gpa, pair[1]);
    }

    return out.toOwnedSlice(gpa);
}

fn rowEmpty(r: swmod.Row) bool {
    return r.note == 0 and r.ins == 0 and r.fx == 0;
}

/// Emit one non-empty row's stream bytes; returns the encoded length.
fn emitRow(gpa: std.mem.Allocator, out: *std.ArrayList(u8), r: swmod.Row) Error!usize {
    if (r.ins == 0 and r.fx == 0) {
        try out.append(gpa, r.note);
        return 1;
    }
    try out.append(gpa, r.note | 0x80);
    if (r.fx == 0) {
        try out.append(gpa, r.ins);
        return 2;
    }
    try out.append(gpa, r.ins | 0x80);
    try out.append(gpa, r.fx);
    if (r.fx < 0x20) {
        try out.append(gpa, r.val);
        return 4;
    }
    return 3;
}

// ---------------------------------------------------------------- tests

const testfiles = @import("testfiles.zig");

fn expectIdentity(set: testfiles.Set) !void {
    const gpa = std.testing.allocator;
    var walk = try set.open(gpa);
    defer walk.close();
    while (try walk.next()) |f| {
        const bytes = f.bytes;
        defer gpa.free(bytes);
        const mod = try swmod.load(gpa, bytes);
        defer mod.deinit();
        const written = try write(gpa, mod);
        defer gpa.free(written);
        if (!std.mem.eql(u8, bytes, written)) {
            const n = @min(bytes.len, written.len);
            var d: usize = 0;
            while (d < n and bytes[d] == written[d]) d += 1;
            std.debug.print(
                "{s}: round trip diverges (orig {d} bytes, ours {d}) at offset {d}\n",
                .{ f.name, bytes.len, written.len, d },
            );
            const lo = d -| 8;
            std.debug.print("  orig:", .{});
            for (bytes[lo..@min(bytes.len, d + 9)]) |b| std.debug.print(" {X:0>2}", .{b});
            std.debug.print("\n  ours:", .{});
            for (written[lo..@min(written.len, d + 9)]) |b| std.debug.print(" {X:0>2}", .{b});
            std.debug.print("\n", .{});
            return error.RoundTripDiverged;
        }
    }
}

test "corpus: write(load(file)) is byte-identical for the named tunes and m64's" {
    for ([_]testfiles.Set{ testfiles.NAMED_TUNES, testfiles.M64_TUNES }) |set| try expectIdentity(set);
}

test "corpus: write(load(file)) is byte-identical for SID-Wizard's 70 example tunes" {
    try expectIdentity(testfiles.ALL_TUNES_AND_ONE);
}

test "hand-built module: load(write(m)) reproduces every field" {
    const gpa = std.testing.allocator;
    // rows exercising every encoding shape + the RLE cases: a >9 run
    // (chunk + chunk), a 2-run (two literals), a 1-tail after a chunk
    var rows = [_]swmod.Row{
        .{ .note = 0x25, .ins = 1 }, // note + ins
        .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, // 12 empty
        .{ .note = 0x2C, .ins = 0x3F, .fx = 0x03, .val = 0x40 }, // legato + big-FX
        .{ .note = 0x30 }, // bare note
        .{}, .{}, // 2 empty (literal pair)
        .{ .ins = 0x52 }, // ins-column small-FX, no note
        .{ .fx = 0x9C }, // fx-column small-FX (no val byte)
        .{ .fx = 0x0D, .val = 0x08 }, // big-FX on an empty note
        .{}, .{}, .{}, .{}, // 4 empty ($00 + $71)
        .{ .note = 0x7E }, // gate off
    };
    var seq0 = [_]u8{ 1, 0xFF, 0x00 };
    var seq1 = [_]u8{ 1, 0xFE };
    var seq2 = [_]u8{ 1, 0xFE };
    var seqs = [3][]u8{ &seq0, &seq1, &seq2 };
    var pats = [1]swmod.Pattern{.{ .rows_data = &rows, .rows = rows.len }};
    var chords = [_]u8{ 0x0C, 0x7F };
    var tempo_tbl = [_]u8{ 0x06, 0x85 };
    var tempos = [1][2]u8{.{ 0x86, 0x06 }};

    const swi = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(swi);
    var insts = [1]swinst.SwInstrument{try swinst.parseSwiFile(swi)};

    var m = swmod.SwModule{
        .allocator = undefined, // storage is test-local
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = rows.len,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &seqs,
        .patterns = &pats,
        .instruments = &insts,
        .chords = &chords,
        .chord_bases = @splat(0),
        .tempo_table = &tempo_tbl,
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &tempos,
    };

    const bytes = try write(gpa, &m);
    defer gpa.free(bytes);
    const back = try swmod.load(gpa, bytes);
    defer back.deinit();

    try std.testing.expectEqual(@as(usize, 1), back.patternCount());
    try std.testing.expectEqual(@as(u8, rows.len), back.patterns[0].rows);
    try std.testing.expectEqualSlices(swmod.Row, &rows, back.patterns[0].rows_data);
    try std.testing.expectEqual(@as(usize, 3), back.sequences.len);
    for (back.sequences, 0..) |s, i| try std.testing.expectEqualSlices(u8, seqs[i], s);
    try std.testing.expectEqualSlices(u8, &chords, back.chords);
    try std.testing.expectEqualSlices(u8, &tempo_tbl, back.tempo_table);
    try std.testing.expectEqual(@as(usize, 1), back.subtune_tempos.len);
    try std.testing.expectEqualSlices(u8, &tempos[0], &back.subtune_tempos[0]);
    try std.testing.expectEqual(m.header.fspeed, back.header.fspeed);
    try std.testing.expectEqual(@as(usize, 1), back.instrumentCount());
    try std.testing.expectEqualSlices(
        u8,
        insts[0].data[0 .. @as(usize, insts[0].size) + 1],
        back.instruments[0].data[0 .. @as(usize, back.instruments[0].size) + 1],
    );
    try std.testing.expectEqualStrings(insts[0].nameTrim(), back.instruments[0].nameTrim());

    // idempotence: writing the reloaded module is byte-identical
    const again = try write(gpa, back);
    defer gpa.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
}

// THE I.1b BAR: an edit that means one byte IS one byte in the file —
// transposes, volumes, tempos, separators and the other five sequences
// all survive it — and putting the undo blob back restores byte
// identity with the original file exactly.
test "sequence edit: one byte in the file, and the undo blob restores identity" {
    const gpa = std.testing.allocator;
    const orig = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/childhood.sws", 1 << 20);
    defer gpa.free(orig);
    const mod = try swmod.load(gpa, orig);
    defer mod.deinit();

    // what a `.swm_seq` undo record keeps: the whole sequence, verbatim
    var before_buf: [swmod.SEQ_CAP]u8 = undefined;
    const seq0 = mod.sequences[0];
    @memcpy(before_buf[0..seq0.len], seq0);
    const before = before_buf[0..seq0.len];

    // retarget the first PATTERN entry to a different pattern number
    var it = swmod.SeqIter{ .seq = seq0 };
    const step: swmod.SeqStep = blk: {
        while (it.next()) |s| {
            if (s.entry == .pattern) break :blk s;
        }
        return error.NoPatternEntry;
    };
    const cur = step.entry.pattern;
    var enc: [2]u8 = undefined;
    const nb = swmod.encodeEntry(.{ .pattern = if (cur == 1) 2 else 1 }, &enc);
    var out: [swmod.SEQ_CAP]u8 = undefined;
    const edited = swmod.seqReplace(seq0, step.at, step.len, nb, &out) orelse
        return error.SurgeryRefused;
    try std.testing.expect(mod.setSeq(0, edited));

    const w1 = try write(gpa, mod);
    defer gpa.free(w1);
    try std.testing.expectEqual(orig.len, w1.len);
    var diffs: usize = 0;
    for (orig, w1) |a, b| {
        if (a != b) diffs += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), diffs);

    // undo = put the blob back: byte-identical with the original file
    try std.testing.expect(mod.setSeq(0, before));
    const w2 = try write(gpa, mod);
    defer gpa.free(w2);
    try std.testing.expectEqualSlices(u8, orig, w2);
}

test "NEW SWM template: write(createTemplate) round-trips byte-identically" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    // the shape NEW SWM promises (VIII.4 — the way SID-Wizard opens):
    // 1SID, the one-row orderlist `01 02 03`, all three phrases empty
    // at 64 rows, every W## blank (s181) — and since s72 a row 001
    // that says END on every track, because every SID-Wizard orderlist
    // ends in an END or a JUMP and a fresh tune should show the law
    // rather than hide it in a `$FF 00` loop (m64)
    try std.testing.expectEqual(@as(usize, 1), mod.chips());
    try std.testing.expectEqual(@as(usize, 3), mod.sequences.len);
    for (mod.sequences, 0..) |s, v|
        try std.testing.expectEqualSlices(u8, &[_]u8{ @intCast(v + 1), 0xFE }, s);
    // NOTHING is materialized — the phrases reach the file because a
    // PLACED pattern is `patternCount`'s reference floor (M27/VIII.1)
    try std.testing.expectEqual(@as(usize, 3), mod.highestPlacedPattern());
    try std.testing.expectEqual(@as(usize, 3), mod.patternCount());
    for (0..3) |p| {
        try std.testing.expect(!mod.patterns[p].live());
        try std.testing.expect(mod.patternIsBlank(p));
        try std.testing.expectEqual(@as(usize, 64), mod.patterns[p].rows_data.len);
    }
    // no instrument yet, and the file still says 1: W01 is written as
    // the unnamed default, which reloads as an empty slot
    for (mod.instruments) |*ins| try std.testing.expect(ins.isBlank());
    try std.testing.expectEqual(@as(usize, 1), mod.instrumentCount());

    const bytes = try write(gpa, mod);
    defer gpa.free(bytes);
    const back = try swmod.load(gpa, bytes);
    defer back.deinit();
    try std.testing.expectEqual(@as(?usize, 0), back.firstBlankInstrument());
    const again = try write(gpa, back);
    defer gpa.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
    // ... and the reloaded W01 passes the parser's own invariants
    var body: [swinst.MAX_SIZE]u8 = undefined;
    const sz = back.instruments[0].size;
    @memcpy(body[0..sz], back.instruments[0].data[0..sz]);
    body[sz] = sz; // the in-file form: size byte where the $FF sat
    _ = try swinst.parseBody(body[0 .. sz + 1], &back.instruments[0].name);
}

// X.7 (s59): the same template in the other three formats. The chip
// count is the ONLY input — it fixes the magic, the geometry, the track
// count and the cap — so this walks all four and asks the file itself.
test "NEW SWS/SWT/SWQ: every format's template writes, reloads and matches" {
    const gpa = std.testing.allocator;
    for (1..swmod.MAX_CHIPS + 1) |chips| {
        const mod = try swmod.createTemplate(gpa, chips);
        defer mod.deinit();
        const tracks = chips * swmod.VOICES;
        try std.testing.expectEqual(chips, mod.chips());
        try std.testing.expectEqual(tracks, mod.tracks());
        try std.testing.expectEqual(tracks, mod.sequences.len);
        // one phrase per voice: `01` ... `0C` on a .swq, each on its own
        // — and the END under it (s72)
        for (mod.sequences, 0..) |s, v|
            try std.testing.expectEqualSlices(u8, &[_]u8{ @intCast(v + 1), 0xFE }, s);
        try std.testing.expectEqual(tracks, mod.highestPlacedPattern());
        try std.testing.expectEqual(tracks, mod.patternCount());
        try std.testing.expectEqual(swmod.instBankCap(chips), mod.instruments.len);
        try std.testing.expectEqual(@as(?usize, 0), mod.firstBlankInstrument());

        const bytes = try write(gpa, mod);
        defer gpa.free(bytes);
        // the MAGIC is the format's own (SWM1/SWMS/SWMT/SWMQ), past the
        // two-byte C64 load address
        try std.testing.expectEqualSlices(u8, swmod.layoutForChips(chips).magic, bytes[2..6]);
        const back = try swmod.load(gpa, bytes);
        defer back.deinit();
        try std.testing.expectEqual(chips, back.chips());
        try std.testing.expectEqual(tracks, back.sequences.len);
        // SW's own default base addresses came along: $D420/$D440/$D460
        // (`CalcSIDaddID` ids 0/6/7) — zeros would stack every chip on
        // one address, which nothing here would ever have noticed
        if (swmod.layoutForChips(chips).sid_id) |off|
            try std.testing.expectEqualSlices(
                u8,
                swmod.SID_ID_DEFAULTS[0 .. chips - 1],
                back.raw_header[off..][0 .. chips - 1],
            );
        const again = try write(gpa, back);
        defer gpa.free(again);
        try std.testing.expectEqualSlices(u8, bytes, again);
    }
}

// The [+ SUBTUNE] button's file half: a subtune the SESSION made has to
// reach the disk as a subtune SID-Wizard reads back, which is the header
// byte `seqamo` (= subtunes x tracks) and one funktempo pair per subtune
// at the tail. Nothing in the writer changed for it — this pins that.
test "[+ SUBTUNE]: a created subtune writes, reloads and re-writes identically" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 1, 2 }) |chips| { // the two formats that hold more than one
        const mod = try swmod.createTemplate(gpa, chips);
        defer mod.deinit();
        const tracks = chips * swmod.VOICES;
        try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());

        const bytes = try write(gpa, mod);
        defer gpa.free(bytes);
        const back = try swmod.load(gpa, bytes);
        defer back.deinit();
        try std.testing.expectEqual(@as(usize, 2), back.subtuneCount());
        try std.testing.expectEqual(tracks * 2, back.sequences.len);
        try std.testing.expectEqual(@as(usize, 2), back.subtune_tempos.len);
        // subtune 2's orderlists are the phrases past subtune 1's, one
        // per track, each ending in its END
        for (0..tracks) |t| {
            try std.testing.expectEqualSlices(u8, &[_]u8{ @intCast(t + 1), 0xFE }, back.sequences[t]);
            try std.testing.expectEqualSlices(
                u8,
                &[_]u8{ @intCast(tracks + t + 1), 0xFE },
                back.sequences[tracks + t],
            );
        }
        // the placed phrases are a REFERENCE FLOOR: both subtunes' worth
        try std.testing.expectEqual(tracks * 2, back.patternCount());
        try std.testing.expectEqualSlices(u8, &swmod.DEF_SUBTEMPO, &back.subtune_tempos[1]);
        // ... and the reload can grow again, with its capacity intact
        try std.testing.expectEqual(swmod.layoutForChips(chips).maxSubtunes(), back.subtuneCap());

        const again = try write(gpa, back);
        defer gpa.free(again);
        try std.testing.expectEqualSlices(u8, bytes, again);
    }
}

test "THE BANK RULE (s41, s181): a fresh bank fills from W01 and round-trips byte-identically" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    // the verb's exact mutation: an instrument into the FIRST BLANK
    // slot of the module's own bank, W01 in a fresh module, so a remix
    // keeps its source's numbers (m64, s181)
    try std.testing.expectEqual(@as(?usize, 0), mod.addInstrument(swinst.defaultInstrument()));
    try std.testing.expectEqual(@as(?usize, 1), mod.addInstrument(swinst.defaultInstrument()));
    try std.testing.expectEqual(@as(usize, 2), mod.instrumentCount());
    try std.testing.expectEqualStrings("saw-solo", mod.instruments[0].nameTrim());
    try std.testing.expectEqualStrings("saw-solo", mod.instruments[1].nameTrim());

    const bytes = try write(gpa, mod);
    defer gpa.free(bytes);
    const back = try swmod.load(gpa, bytes);
    defer back.deinit();
    // insamo saved 2 — the blank tail above it costs the file nothing
    try std.testing.expectEqual(@as(usize, 2), back.instrumentCount());
    try std.testing.expectEqual(swmod.instBankCap(1), back.instruments.len);
    const again = try write(gpa, back);
    defer gpa.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
}

test "spec limits: a dense pattern over 249 stream bytes is refused" {
    const gpa = std.testing.allocator;
    // 63 x 4-byte rows = 252 + terminator > 249
    var rows: [63]swmod.Row = undefined;
    for (&rows, 0..) |*r, i| {
        r.* = .{ .note = @intCast(1 + (i % 0x5F)), .ins = 1, .fx = 0x01, .val = 0x10 };
    }
    var seq0 = [_]u8{ 1, 0xFE };
    var seqs = [3][]u8{ &seq0, &seq0, &seq0 };
    var pats = [1]swmod.Pattern{.{ .rows_data = &rows, .rows = rows.len }};
    var tempos = [1][2]u8{.{ 0x86, 0x06 }};
    var m = swmod.SwModule{
        .allocator = undefined,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 63,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &seqs,
        .patterns = &pats,
        .instruments = &.{},
        .chords = &.{},
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &tempos,
    };
    try std.testing.expectError(Error.PatternTooBig, write(gpa, &m));
}

test "XXXV.6: a phrase goes back to untouched, whatever stood in it, and its rows are used again" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    const first = try write(gpa, mod);
    defer gpa.free(first);
    const was = mod.patterns[40].len();
    var rows: [swmod.ROWS_CAP]swmod.Row = @splat(.{ .note = 0x20, .ins = 1 });
    // shorter, as long, longer - and with another PHRASE LEN set in between,
    // which reaches nobody who has a length already
    for ([_]usize{ 8, was, swmod.ROWS_CAP }, [_]u8{ 0, 0, 24 }) |n, dpl| {
        if (dpl != 0) mod.header.default_pattern_len = dpl;
        try std.testing.expect(mod.setPatternRows(40, rows[0..n]));
        const had = mod.patterns[40].rows_data.ptr;
        try std.testing.expectEqual(@as(usize, 41), mod.patternCount());
        try std.testing.expect(mod.releasePattern(40, was));
        try std.testing.expect(!mod.patterns[40].live() and mod.patternIsBlank(40));
        try std.testing.expectEqual(was, mod.patterns[40].len());
        try std.testing.expect(mod.releasePattern(40, was)); // twice is once
        // the same rows again, and nothing of the old ones in them
        try std.testing.expect(mod.materializePattern(40));
        try std.testing.expectEqual(had, mod.patterns[40].rows_data.ptr);
        for (mod.patterns[40].rows_data) |r| try std.testing.expectEqual(swmod.Row{}, r);
        try std.testing.expect(mod.releasePattern(40, was));
        mod.header.default_pattern_len = @intCast(was);
        const now = try write(gpa, mod);
        defer gpa.free(now);
        try std.testing.expectEqualSlices(u8, first, now);
    }
    try std.testing.expect(!mod.releasePattern(swmod.PATTERNS_CAP, 8));
    try std.testing.expect(!mod.releasePattern(1, 0) and !mod.releasePattern(1, swmod.ROWS_CAP + 1));
    for ([_]usize{ 100, 105, 105, 102 }, 1..) |n, chips|
        try std.testing.expectEqual(n, swmod.layoutForChips(chips).maxPhrases());
}
