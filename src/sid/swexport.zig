//! EXPORT SID -> .SWM — build a real SwModule from a duet's SD columns.
//!
//! The other half of the format decision's export guarantee: SID notes
//! authored in the IT grid (the SW-in-IT dialect on M7 hybrid channels)
//! become a standalone SID-Wizard module. The mapping is the dialect
//! read backwards — ins bytes and big/small-FX are ALREADY SW encoding
//! (sdfx.decodeSdFx unwraps the $17 escape), notes map through the
//! hybrid's own mapNote (sw = it - 12, octave-wrapped into range), so
//! the exported module replays the exact register stream the duet's
//! hybrid produced (pinned by the export oracle in the player tests).
//!
//! What cannot travel is refused or counted, never silently mangled:
//! - speed < 3 refused (SW NORMAL player needs tick 2 to exist)
//! - pool > 36 refused (SW's selectable-instrument cap, MAXINSTAMOUNT)
//! - > 127 patterns refused (the orderlist's pattern-number space)
//! - time-family big-FX $10-$15/$1D/$1E dropped + counted. $10-$12/
//!   $15/$1D/$1E no-op in the duet so they must not fire here either;
//!   $13 SDx / $14 Txx DO run in the duet — as IT-clock effects the
//!   standalone SWM cannot express (time belongs to the IT master).
//!   Either way the byte is dropped and the receipt says so.
//! - the resonance small FX ($Fx) and the filter table jump ($0B) from a
//!   chip past the FIRST dropped + counted: SID-Wizard's player stores
//!   both in chip 1's filter whatever chip the track plays (s180), so in
//!   the .sws they would bend another chip's sound. The duet's own chip
//!   does what they say.
//! - out-of-range notes octave-wrapped + counted (what the duet PLAYS
//!   is what exports), dangling ins refs counted (silent both sides)
//!
//! The TEMPO table exports empty (the duet's tempo semantics ARE the
//! empty table — time belongs to the IT master); the CHORD table
//! exports the SESSION's own since s37 (the .zon grew one, so what
//! the duet played is what the .swm carries).

const std = @import("std");
const itf = @import("../it/format.zig");
const sdfx = @import("sdfx.zig"); // the SD column's dialect (XXI.c)
const fxm = @import("../audio/fx.zig");
const swmod = @import("swmod.zig");
const swinst = @import("swinst.zig");
const swhy = @import("swhybrid.zig");

pub const MAX_SW_INSTRUMENTS = 36; // MAXINSTAMOUNT 37 = ins 1..36 select

/// SID-Wizard's instrument cap SHRINKS as chips are added — the C64 runs
/// out of memory, not out of numbering (settings.cfg's per-SID_AMOUNT
/// blocks: maxinstamount 37/30/27/23, minus the unusable slot 0). A
/// second chip therefore costs you seven instruments, which is why the
/// cockpit prints the number on the row where the chip is switched on.
/// (The number itself lives in `swmod.instBankCap` — it IS the bank's
/// address space since VIII.3b, and the loader has to know it.)
pub fn instCap(chips: usize) usize {
    return swmod.instBankCap(chips);
}

pub const BuildError = error{
    OutOfMemory,
    NoSidChannels,
    SpeedOutOfRange, // SW NORMAL needs 3 <= tempo <= 127
    TooManyInstruments, // pool over the chip count's instrument cap
    TooManyPatterns, // over the orderlist's $7F pattern-number space
    PatternTooLong, // an IT pattern over SWM's 248 rows
    TooManyChips, // more chips than SID-Wizard's four
};

/// What the conversion dropped or bent — the receipt's raw material.
pub const Stats = struct {
    patterns: usize = 0, // SWM patterns built (after dedup)
    notes: usize = 0, // real notes exported
    dropped_tempo_fx: usize = 0, // $10-$15/$1D/$1E bytes (no-ops here)
    dropped_duet_fx: usize = 0, // M33 sends: a 6581 has no reverb
    dropped_chip_fx: usize = 0, // $Fx/$0B past the first chip (firstChipFx)
    wrapped_notes: usize = 0, // notes octave-wrapped into SW range
    dangling_ins: usize = 0, // ins refs beyond the pool (silent)
};

pub const Options = struct {
    /// IT initial speed -> the SWM's single tempo (ticks per row).
    speed: u8,
    /// 40-char header info line (name/author); space-padded/truncated.
    author: []const u8 = "",
    /// The session's chord table (s37) — copied into the module so
    /// the exported .swm carries what the duet played.
    chords: []const u8 = &.{},
};

/// Build a standalone SwModule from the module's SD columns.
///
/// `channels` are 0-based IT channel indices in CHIP-THEN-VOICE order —
/// chip 1 voice 1..3, chip 2 voice 1..3, and so on — which is exactly
/// how SID-Wizard stores its orderlists (SWMconvert.c's GenerateSWS
/// writes subtune-major, track-minor). The count decides the format:
/// 3 channels is a .swm, 6 a .sws, 9 a .swt, 12 a .swq. A voice with no
/// channel behind it (rig.UNBOUND, or a short list) exports an empty
/// track. The returned module owns all its storage (deinit as usual).
pub fn build(
    gpa: std.mem.Allocator,
    m: *const itf.Module,
    channels: []const u8,
    pool: []const swinst.SwInstrument,
    opts: Options,
    stats: ?*Stats,
) BuildError!*swmod.SwModule {
    if (channels.len == 0) return BuildError.NoSidChannels;
    if (channels.len > swmod.MAX_TRACKS) return BuildError.TooManyChips;
    if (opts.speed < 3 or opts.speed > 0x7F) return BuildError.SpeedOutOfRange;
    // one chip per started group of three voices
    const chips = (channels.len + swmod.VOICES - 1) / swmod.VOICES;
    const layout = swmod.layoutForChips(chips);
    const tracks = layout.tracks();
    // THE CONTENT, not the address space (VIII.3b): the session hands
    // over all 36 S## slots and only the filled ones can be over a cap
    var pool_len = pool.len;
    while (pool_len > 0 and pool[pool_len - 1].isBlank()) pool_len -= 1;
    if (pool_len > instCap(chips)) return BuildError.TooManyInstruments;
    var st_local = Stats{};
    const st = if (stats) |s| s else &st_local;
    st.* = .{};

    const mod = try gpa.create(swmod.SwModule);
    errdefer gpa.destroy(mod);
    mod.* = .{
        .allocator = gpa,
        .layout = layout,
        .raw_header = swmod.headerTemplate(chips),
        .header = .{
            .fspeed = 1, // the hybrid runs 1 call per tracker tick
            .highlight = 4,
            .default_pattern_len = 64,
            .driver_type = 0, // normal (the corpus default)
            .tuning_type = 0, // 440 Hz PAL
            .author = authorField(opts.author),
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
    errdefer deinitPartial(gpa, mod);

    // ---------------------------------------------------- instruments
    // the bank is an ADDRESS SPACE like a loaded module's (VIII.3b) —
    // an exported module the session ADOPTS has to be editable exactly
    // like one off disk, and `deinit` frees the whole capacity region
    mod.instruments = try swmod.allocInstBank(gpa, chips, pool_len);
    @memcpy(mod.instruments[0..pool_len], pool[0..pool_len]);

    // single tempo: [speed | $80, speed | $80] (loops on slot 0). The
    // PARKED right byte keeps bit7 too — SID-Wizard's own defsubtempo2
    // does ($83), and a funktempo toggle (bit7 off the LEFT byte) makes
    // the right byte the pair's terminator, without which SW's player
    // walks off the pair into the track slots. (s80)
    {
        const tempos = try gpa.alloc([2]u8, 1);
        tempos[0] = .{ opts.speed | 0x80, opts.speed | 0x80 };
        mod.subtune_tempos = tempos;
    }
    // capacity-backed (IV.4): an exported module the session ADOPTS
    // must be chord-editable like a loaded one — and it carries the
    // session's chord table out (s37)
    const cbuf = try gpa.alloc(u8, swmod.CHORDS_CAP);
    const nch = @min(opts.chords.len, swmod.CHORDS_CAP);
    @memcpy(cbuf[0..nch], opts.chords[0..nch]);
    mod.chords = cbuf[0..nch];
    mod.chords_cap = cbuf.len;
    swmod.computeChordBases(mod.chords, &mod.chord_bases);
    // capacity-backed for the same adoption reason: the session that
    // ADOPTS this export gets a live tempo pane like any loaded module
    // (the table itself still exports EMPTY — the duet's tempo
    // semantics ARE the empty table)
    const tbuf = try gpa.alloc(u8, swmod.TEMPO_CAP);
    mod.tempo_table = tbuf[0..0];
    mod.tempo_cap = tbuf.len;

    // ----------------------------- patterns: one per (it pattern, track)
    // dedup'd by that key; all-empty patterns also dedup by row count
    const nv = channels.len;
    var pat_map = std.AutoHashMap(u32, u8).init(gpa); // key -> 1-based swm ptn
    defer pat_map.deinit();
    var empty_map = std.AutoHashMap(u16, u8).init(gpa); // rows -> swm ptn
    defer empty_map.deinit();
    var pats: std.ArrayList(swmod.Pattern) = .{};
    errdefer {
        for (pats.items) |p| swmod.freePatternRows(gpa, p.rows_data);
        pats.deinit(gpa);
    }
    var seqs: [swmod.MAX_TRACKS]std.ArrayList(u8) = @splat(.{});
    // defer, not errdefer: allocSeq COPIES the bytes out below, so the
    // lists are ours to free on success and failure alike
    defer for (&seqs) |*s| s.deinit(gpa);

    for (m.orders) |ord| {
        if (ord >= 0xFE) continue; // +++ / --- markers
        if (ord >= m.patterns.len) continue; // dangling order entry
        const itp = &m.patterns[ord];
        if (itp.rows == 0 or itp.rows > 248) return BuildError.PatternTooLong;
        for (0..tracks) |v| {
            var ptn_no: u8 = undefined;
            // a parked/unbound voice exports an empty track rather than
            // shifting its neighbours up (the rig's UNBOUND rule)
            const bound = v < nv and channels[v] < itf.MAX_CHANNELS;
            if (bound) {
                const key: u32 = @as(u32, ord) * 16 + @as(u32, @intCast(v));
                if (pat_map.get(key)) |n| {
                    ptn_no = n;
                } else {
                    ptn_no = try convertPattern(
                        gpa,
                        &pats,
                        &empty_map,
                        itp,
                        channels[v],
                        pool_len,
                        v < swmod.VOICES,
                        st,
                    );
                    try pat_map.put(key, ptn_no);
                }
            } else {
                ptn_no = try emptyPattern(gpa, &pats, &empty_map, itp.rows);
            }
            try seqs[v].append(gpa, ptn_no);
        }
    }
    // an empty song still needs one pattern + a playable orderlist
    if (seqs[0].items.len == 0) {
        const n = try emptyPattern(gpa, &pats, &empty_map, 64);
        for (seqs[0..tracks]) |*s| try s.append(gpa, n);
    }
    for (seqs[0..tracks]) |*s| { // loop the whole song, SW style: $FF -> pos 0
        try s.append(gpa, 0xFF);
        try s.append(gpa, 0x00);
    }
    st.patterns = pats.items.len;

    // the capacity table (IV.2's contract): deinit frees PATTERNS_CAP
    // slots, so the builder must allocate them — toOwnedSlice's exact
    // allocation would be an invalid free at teardown
    const pat_table = try swmod.allocPatternTable(gpa, pats.items.len, 64);
    @memcpy(pat_table[0..pats.items.len], pats.items);
    mod.patterns = pat_table;
    pats.clearAndFree(gpa);
    const seq_slices = try gpa.alloc([]u8, tracks);
    // (alloc after the pattern move so errdefer ownership stays simple)
    var filled: usize = 0;
    errdefer {
        for (seq_slices[0..filled]) |s| swmod.freeSeq(gpa, s);
        gpa.free(seq_slices);
    }
    for (seqs[0..tracks], 0..) |*s, i| {
        // through allocSeq, so SwModule.deinit's freeSeq sizing holds
        // for exported modules exactly as for loaded ones
        seq_slices[i] = try swmod.allocSeq(gpa, s.items);
        filled = i + 1;
    }
    mod.sequences = seq_slices;
    return mod;
}

/// The tempo-family big-FX the dialect declares no-ops (executable law
/// in swhybrid) — they must not fire in the export either.
pub fn tempoFamilyBigFx(fx: u8) bool {
    return (fx >= 0x10 and fx <= 0x15) or fx == 0x1D or fx == 0x1E;
}

/// The two FX SID-Wizard always sends to the FIRST chip (player.asm:
/// SMALFXF `sta RESONIB+1`, BIGFX0B `sta flprog1.FLTPOSI+1`) — `fx` as
/// the SW byte, big or small.
pub fn firstChipFx(fx: u8) bool {
    return fx == 0x0B or fx & 0xF0 == 0xF0;
}

fn convertPattern(
    gpa: std.mem.Allocator,
    pats: *std.ArrayList(swmod.Pattern),
    empty_map: *std.AutoHashMap(u16, u8),
    itp: *const itf.Pattern,
    chan: u8,
    pool_len: usize,
    first_chip: bool,
    st: *Stats,
) BuildError!u8 {
    const rows = try gpa.alloc(swmod.Row, itp.rows);
    defer gpa.free(rows); // appendPattern COPIES (capacity contract)
    var any = false;
    for (rows, 0..) |*out, r| {
        const cell = itp.at(r, chan);
        var row = swmod.Row{};
        switch (cell.note) {
            0 => {},
            itf.NOTE_OFF, itf.NOTE_CUT, itf.NOTE_FADE => row.note = 0x7E,
            else => {
                row.note = swhy.mapNote(cell.note);
                if (@as(i16, cell.note) - 12 != row.note) st.wrapped_notes += 1;
                st.notes += 1;
            },
        }
        // ins byte verbatim — the dialect IS the SW encoding
        row.ins = cell.ins & 0x7F;
        if (row.ins >= 1 and row.ins < 0x3F and row.ins > pool_len)
            st.dangling_ins += 1;
        switch (sdfx.decodeSdFx(cell)) {
            .none => {},
            .big => |b| {
                if (tempoFamilyBigFx(b.fx)) {
                    st.dropped_tempo_fx += 1;
                } else if (!first_chip and firstChipFx(b.fx)) {
                    st.dropped_chip_fx += 1;
                } else {
                    row.fx = b.fx;
                    row.val = b.val;
                }
            },
            .small => |s| if (!first_chip and firstChipFx(s)) {
                st.dropped_chip_fx += 1;
            } else {
                row.fx = s;
            },
            // M33: the grid's own sends drive the ROOM, and the room
            // does not fit in a .swm — the receipt says so rather than
            // shipping a byte the C64 would read as a cutoff shift.
            .duet => st.dropped_duet_fx += 1,
        }
        if (row.note != 0 or row.ins != 0 or row.fx != 0) any = true;
        out.* = row;
    }
    if (!any) // nothing on this voice: share the empty pattern
        return emptyPattern(gpa, pats, empty_map, itp.rows);
    return appendPattern(gpa, pats, rows, itp.rows);
}

fn emptyPattern(
    gpa: std.mem.Allocator,
    pats: *std.ArrayList(swmod.Pattern),
    empty_map: *std.AutoHashMap(u16, u8),
    rows: u16,
) BuildError!u8 {
    if (empty_map.get(rows)) |n| return n;
    const rd = try gpa.alloc(swmod.Row, rows);
    defer gpa.free(rd);
    for (rd) |*r| r.* = .{};
    const n = try appendPattern(gpa, pats, rd, rows);
    try empty_map.put(rows, n);
    return n;
}

/// The one road into the pattern list — COPIES through
/// allocPatternRows, so every built module speaks the capacity
/// contract SwModule.deinit (and the II.2 resize verb) relies on.
fn appendPattern(
    gpa: std.mem.Allocator,
    pats: *std.ArrayList(swmod.Pattern),
    rows_data: []const swmod.Row,
    rows: u16,
) BuildError!u8 {
    if (pats.items.len >= 0x7F) return BuildError.TooManyPatterns;
    const backed = try swmod.allocPatternRows(gpa, rows_data);
    errdefer swmod.freePatternRows(gpa, backed);
    try pats.append(gpa, .{ .rows_data = backed, .rows = @intCast(rows) });
    return @intCast(pats.items.len); // 1-based
}

fn authorField(s: []const u8) [40]u8 {
    var out: [40]u8 = @splat(' ');
    const n = @min(s.len, out.len);
    @memcpy(out[0..n], s[0..n]);
    return out;
}

/// Free a partially-built module (build's errdefer; a fully built one
/// uses SwModule.deinit).
fn deinitPartial(gpa: std.mem.Allocator, mod: *swmod.SwModule) void {
    for (mod.sequences) |s| swmod.freeSeq(gpa, s);
    if (mod.sequences.len > 0) gpa.free(mod.sequences);
    if (mod.patterns.len > 0) swmod.freePatternTable(gpa, mod.patterns);
    if (mod.instruments.len > 0) gpa.free(mod.instruments);
    if (mod.chords_cap > 0)
        gpa.free(mod.chords.ptr[0..mod.chords_cap])
    else if (mod.chords.len > 0) gpa.free(mod.chords);
    if (mod.tempo_table.len > 0) gpa.free(mod.tempo_table);
    if (mod.subtune_tempos.len > 0) gpa.free(mod.subtune_tempos);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "export: dialect cells become SW rows, tempo family drops, dedup shares" {
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "exp");
    defer m.deinit();
    // pattern 0, 64 rows; SD channels 4,5,6 (the template rig)
    const p = &m.patterns[0];
    const put = struct {
        fn f(pt: *itf.Pattern, row: usize, chan: usize, c: itf.Cell) void {
            pt.cells[row * itf.MAX_CHANNELS + chan] = c;
        }
    }.f;
    put(p, 0, 4, .{ .note = 49, .ins = 1 }); // C-4 -> SW $25
    put(p, 2, 4, .{ .fx = 0x03, .fxparam = 0x40 }); // big-FX porta
    put(p, 4, 4, .{ .fx = sdfx.SMALL_FX_ESCAPE, .fxparam = 0x9C }); // small vib rate
    put(p, 6, 4, .{ .note = itf.NOTE_OFF }); // gate off
    put(p, 8, 4, .{ .note = 49, .ins = 0x3F }); // legato
    put(p, 10, 4, .{ .fx = 0x14, .fxparam = 0x80 }); // Txx: tempo family -> dropped
    put(p, 12, 4, .{ .note = 1 }); // C-0: below SW range -> wraps up
    // M33: a DUET send is the mixer's, not the chip's -> dropped whole
    put(p, 14, 4, .{ .fx = fxm.SD_SEND_FX[1], .fxparam = 40 });
    put(p, 0, 5, .{ .note = 61, .ins = 2 }); // voice 1 has content
    // voice 2 (chan 6) stays empty -> shares the empty pattern

    var st = Stats{};
    const sm = try build(gpa, m, &.{ 4, 5, 6 }, &.{}, .{ .speed = 6, .author = "EXP TEST" }, &st);
    defer sm.deinit();

    try t.expectEqual(@as(usize, 3), sm.sequences.len);
    // voices 0/1 got their own patterns, voice 2 the shared empty
    try t.expectEqual(@as(usize, 3), sm.patternCount());
    try t.expectEqual(@as(u8, 1), sm.sequences[0][0]);
    try t.expectEqual(@as(u8, 2), sm.sequences[1][0]);
    try t.expectEqual(@as(u8, 3), sm.sequences[2][0]);
    // every orderlist loops to 0
    for (sm.sequences) |s| {
        try t.expectEqual(@as(u8, 0xFF), s[s.len - 2]);
        try t.expectEqual(@as(u8, 0x00), s[s.len - 1]);
    }
    const rows = sm.patterns[0].rows_data;
    try t.expectEqual(@as(usize, 64), rows.len);
    try t.expectEqual(swmod.Row{ .note = 0x25, .ins = 1 }, rows[0]);
    try t.expectEqual(swmod.Row{ .fx = 0x03, .val = 0x40 }, rows[2]);
    try t.expectEqual(swmod.Row{ .fx = 0x9C }, rows[4]); // escape unwrapped
    try t.expectEqual(swmod.Row{ .note = 0x7E }, rows[6]);
    try t.expectEqual(swmod.Row{ .note = 0x25, .ins = 0x3F }, rows[8]);
    try t.expectEqual(swmod.Row{}, rows[10]); // Txx dropped whole
    try t.expectEqual(@as(u8, 0x01), rows[12].note); // C-0 wrapped to C-1
    try t.expectEqual(swmod.Row{}, rows[14]); // the send does not travel
    try t.expectEqual(@as(usize, 1), st.dropped_duet_fx);
    try t.expectEqual(@as(usize, 1), st.dropped_tempo_fx);
    try t.expectEqual(@as(usize, 1), st.wrapped_notes);
    // single tempo 6 with the parked byte bit7-set (s80 — the SW
    // funktempo-toggle terminator invariant), fspeed 1, empty tables
    try t.expectEqual([2]u8{ 0x86, 0x86 }, sm.subtune_tempos[0]);
    try t.expectEqual(@as(u8, 1), sm.header.fspeed);
    try t.expectEqual(@as(usize, 0), sm.chords.len);
    // the header info line carries the author
    try t.expect(std.mem.startsWith(u8, swmod.authorTrim(&sm.header), "EXP TEST"));
}

test "export: constraint surfacing — speed and instrument caps refuse" {
    const gpa = t.allocator;
    const m = try itf.Module.createEmpty(gpa, "caps");
    defer m.deinit();
    try t.expectError(
        BuildError.SpeedOutOfRange,
        build(gpa, m, &.{4}, &.{}, .{ .speed = 2 }, null),
    );
    var big_pool: [37]swinst.SwInstrument = undefined;
    for (&big_pool) |*i| i.* = std.mem.zeroes(swinst.SwInstrument);
    try t.expectError(
        BuildError.TooManyInstruments,
        build(gpa, m, &.{4}, &big_pool, .{ .speed = 6 }, null),
    );
}

test "export: $Fx and $0B leave with the first chip only" {
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "chips");
    defer m.deinit();
    const p = &m.patterns[0];
    for ([_]usize{ 4, 7 }) |chan| { // chip 1 voice 1, chip 2 voice 1
        p.cells[0 * itf.MAX_CHANNELS + chan] = .{ .fx = sdfx.SMALL_FX_ESCAPE, .fxparam = 0xF9 };
        p.cells[1 * itf.MAX_CHANNELS + chan] = .{ .fx = 0x0B, .fxparam = 0x01 };
        p.cells[2 * itf.MAX_CHANNELS + chan] = .{ .fx = sdfx.SMALL_FX_ESCAPE, .fxparam = 0xB4 }; // the band travels
    }
    var st = Stats{};
    const sm = try build(gpa, m, &.{ 4, 5, 6, 7, 8, 9 }, &.{}, .{ .speed = 6 }, &st);
    defer sm.deinit();
    try t.expectEqual(@as(usize, 2), st.dropped_chip_fx);
    const one = sm.patterns[sm.sequences[0][0] - 1].rows_data;
    const two = sm.patterns[sm.sequences[3][0] - 1].rows_data;
    try t.expectEqual(swmod.Row{ .fx = 0xF9 }, one[0]);
    try t.expectEqual(swmod.Row{ .fx = 0x0B, .val = 1 }, one[1]);
    try t.expectEqual(swmod.Row{}, two[0]);
    try t.expectEqual(swmod.Row{}, two[1]);
    try t.expectEqual(swmod.Row{ .fx = 0xB4 }, two[2]);
}
