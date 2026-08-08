//! THE IMPORT (M24) — pulling an instrument out of somebody else's
//! SID-Wizard module, as a pure movy-free reducer in the chordedit
//! mold: the cursor lives with the caller (`hud.State.import`), the
//! decision comes back as a VALUE (the instrument as it will land, plus
//! the destination chord table when one travels with it), and the unit
//! tests judge the BYTES the import stores.
//!
//! WHY THIS IS SMALL. A SID-Wizard instrument's only reference to
//! anything outside itself is byte $08, the default chord number:
//! every other field — ADSR, hard restart, vibrato, octave, arp speed,
//! all three tables and every jump target — is instrument-base-relative
//! and self-contained. That is what makes `.swi` a file at all, and it
//! is why "+CHORDS" is not one nicety among several but THE
//! completeness condition for an import out of a module.
//!
//! WHEN A CHORD ACTUALLY TRAVELS (m64's ruling, s45). Byte $08 is only
//! live when the instrument's WF-arp table CALLS it — an arp column of
//! `$7F`, "run CURCHORD" (docs/RESEARCH-SIDWIZARD.md, credit Hermit).
//! Real modules set the byte on everything: in `clear-sky.swm` all 17
//! instruments read `chord 1` and only FOUR contain a `$7F` row. So the
//! trigger is the call, not the byte, or importing a kick drum would
//! drag a chord nobody plays into the destination table. The trap
//! inside the scan: a `[$FE xx yy]` jump row's second byte is a table
//! POSITION, not an arp — a jump to $7F would false-positive.
//!
//! WHERE IT LANDS. An identical chord already in our table is REUSED
//! (m64: dedupe) — the SID-Wizard way, where the table is shared song
//! furniture and two instruments naming one chord is normal. Otherwise
//! the lowest EMPTY number takes it, else the table grows by one. Two
//! ceilings refuse: 32 chord numbers, and the format's own 255-byte
//! packed length. A refusal never costs the instrument — it lands
//! anyway, with its chord byte left naming the source's number and a
//! receipt that says so (m64: "we notify but do not fail the import").

const std = @import("std");
const swinst = @import("../sid/swinst.zig");
const swmod = @import("../sid/swmod.zig");
const chordedit = @import("chordedit.zig");

pub const Ins = swinst.SwInstrument;

/// The picker's cursor and its one switch. The caller owns it; the
/// source module is the session's (see main.zig's import_src).
pub const Picker = struct {
    sel: usize = 0,
    scroll: usize = 0,
    /// m64's ruling: OFF by default — an import is an instrument, and
    /// the chord that rides along is the deliberate half.
    with_chords: bool = false,
};

pub const Dir = enum { up, down, page_up, page_down, home, end };

/// List movement, fxpick's own shape (the scroll follows the cursor;
/// `vis` is what the popup can show).
pub fn move(p: *Picker, n: usize, vis: usize, d: Dir) void {
    if (n == 0) return;
    p.sel = switch (d) {
        .up => p.sel -| 1,
        .down => @min(p.sel + 1, n - 1),
        .page_up => p.sel -| vis,
        .page_down => @min(p.sel + vis, n - 1),
        .home => 0,
        .end => n - 1,
    };
    if (p.sel < p.scroll) p.scroll = p.sel;
    if (p.sel >= p.scroll + vis) p.scroll = p.sel + 1 - vis;
    if (p.scroll + vis > n) p.scroll = n -| vis;
}

// --------------------------------------------------------- the chord fact

/// Does this instrument's WF-arp table CALL a chord ($7F in the arp
/// column of a real row)? Jump rows ($FE) carry a table position in
/// that byte, not an arp; $FF ends the table.
pub fn callsChord(inst: *const Ins) bool {
    const limit = @min(inst.data[swinst.OFF_PW_PTR], @as(u8, swinst.MAX_SIZE));
    var i: usize = swinst.WF_TABLE;
    while (i + 2 < limit) : (i += 3) {
        const wf = inst.data[i];
        if (wf == 0xFF) return false; // table end
        if (wf == 0xFE) continue; // jump row: [FE, pos, -]
        if (inst.data[i + 1] == 0x7F) return true;
    }
    return false;
}

/// The chord number this instrument would RUN, or null when it never
/// calls one. Byte $08 of 0 is chord 1 in the player (chordBase(0) and
/// chordBase(1) are both the table's start), so it reads as 1 here —
/// import has to make that implicit reference explicit, since our
/// chord 1 is not their chord 1.
pub fn chordOf(inst: *const Ins) ?u8 {
    if (!callsChord(inst)) return null;
    const n = inst.data[swinst.OFF_DEF_CHORD];
    if (n == 0) return 1;
    if (n > chordedit.MAX_CHORD) return null; // out of the format's range
    return n;
}

/// One picker line: what the list shows about an instrument, and the
/// cue that makes the +CHORDS switch legible.
pub const Row = struct {
    num: u8, // 1-based, as the rack and the patterns name it
    name: []const u8,
    size: u8,
    /// The chord it runs, when it runs one.
    chord: ?u8 = null,
    /// How many semitone entries that chord holds in the SOURCE table
    /// (0 = empty or absent — nothing to bring).
    chord_len: usize = 0,
};

pub fn row(src: *const swmod.SwModule, idx: usize) Row {
    const inst = &src.instruments[idx];
    var r = Row{
        .num = @intCast(idx + 1),
        .name = inst.nameTrim(),
        .size = inst.size,
    };
    if (chordOf(inst)) |c| {
        r.chord = c;
        r.chord_len = chordedit.view(src.chords, c).entries.len;
    }
    return r;
}

// ------------------------------------------------------------- the plan

pub const Full = enum {
    /// 32 chord numbers, all taken.
    numbers,
    /// The packed table's own 255-byte length byte.
    bytes,

    pub fn why(self: Full) []const u8 {
        return switch (self) {
            .numbers => "32 chords, all taken",
            .bytes => "the chord table's 255 bytes are full",
        };
    }
};

/// What an import WILL do, decided before anything moves.
pub const Plan = struct {
    /// The instrument as it will land — byte $08 rewritten when the
    /// chord found a home here.
    inst: Ins,
    /// The number it names in the SOURCE module (null = no chord call).
    chord_src: ?u8 = null,
    /// ... and the number it will name HERE.
    chord_dst: ?u8 = null,
    /// The destination table as it becomes; null = it does not change
    /// (no chord travelled, or an identical one was already there).
    chords: ?[]const u8 = null,
    /// The chord was already here under `chord_dst` — nothing copied.
    reused: bool = false,
    /// The chord could not travel; the instrument still lands.
    full: ?Full = null,
};

/// The one decision. `out` receives the rebuilt destination table when
/// the plan grows it (chordedit's caller-buffer idiom — no allocator in
/// a reducer).
pub fn plan(
    src_inst: *const Ins,
    src_chords: []const u8,
    dst_chords: []const u8,
    with_chords: bool,
    out: *[swmod.CHORDS_CAP]u8,
) Plan {
    var p = Plan{ .inst = src_inst.* };
    if (!with_chords) return p;

    const num = chordOf(src_inst) orelse return p;
    const v = chordedit.view(src_chords, num);
    // m64's rule: an EMPTY chord is not worth a slot. A $7F row over an
    // empty chord steps straight back to the arp table either way.
    if (!v.exists or v.entries.len == 0) return p;
    p.chord_src = num;

    // 1. dedupe — an identical chord already here is the same chord
    if (findChord(dst_chords, v.entries, v.term)) |k| {
        p.chord_dst = k;
        p.reused = true;
        p.inst.data[swinst.OFF_DEF_CHORD] = k;
        return p;
    }

    // 2. the lowest EMPTY number, else one past the end
    const have = chordedit.count(dst_chords);
    var dst: usize = have + 1;
    var k: usize = 1;
    while (k <= have) : (k += 1) {
        if (chordedit.view(dst_chords, @intCast(k)).entries.len == 0) {
            dst = k;
            break;
        }
    }
    if (dst > chordedit.MAX_CHORD) {
        p.full = .numbers;
        return p;
    }
    const rebuilt = chordedit.rebuild(dst_chords, @intCast(dst), v.entries, v.term, out) orelse {
        p.full = .bytes;
        return p;
    };
    p.chord_dst = @intCast(dst);
    p.chords = rebuilt;
    p.inst.data[swinst.OFF_DEF_CHORD] = @intCast(dst);
    return p;
}

/// The number of a chord already holding exactly these entries and this
/// terminator, or null. Empty chords never match — they are slots, not
/// content.
fn findChord(chords: []const u8, entries: []const u8, term: u8) ?u8 {
    if (entries.len == 0) return null;
    const n = chordedit.count(chords);
    var k: usize = 1;
    while (k <= n and k <= chordedit.MAX_CHORD) : (k += 1) {
        const v = chordedit.view(chords, @intCast(k));
        if (v.entries.len == entries.len and v.term == term and
            std.mem.eql(u8, v.entries, entries)) return @intCast(k);
    }
    return null;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

/// An instrument with one WF-arp row, PW table right after it.
fn mkIns(arp_rows: []const [3]u8, chord: u8) Ins {
    var inst = Ins{ .data = @splat(0xFF), .size = 0, .name = @splat(' ') };
    @memset(inst.data[0..swinst.WF_TABLE], 0);
    inst.data[swinst.OFF_DEF_CHORD] = chord;
    var i: usize = swinst.WF_TABLE;
    for (arp_rows) |r| {
        @memcpy(inst.data[i..][0..3], &r);
        i += 3;
    }
    inst.data[i] = 0xFF;
    inst.data[swinst.OFF_PW_PTR] = @intCast(i + 1);
    inst.size = @intCast(i + 1);
    return inst;
}

test "the chord call is a $7F ARP, not the byte" {
    // the shape real modules are full of: a chord byte nothing runs
    const plain = mkIns(&.{ .{ 0x81, 0xDF, 0x00 }, .{ 0x41, 0xA0, 0x00 } }, 1);
    try t.expect(!callsChord(&plain));
    try t.expectEqual(@as(?u8, null), chordOf(&plain));

    const arps = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x51, 0x7F, 0x00 } }, 5);
    try t.expect(callsChord(&arps));
    try t.expectEqual(@as(?u8, 5), chordOf(&arps));

    // a JUMP row's second byte is a table position, not an arp
    const jump = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0xFE, 0x7F, 0x00 } }, 3);
    try t.expect(!callsChord(&jump));

    // $FF ends the table: a $7F past it is not reachable
    var ended = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x51, 0x7F, 0x00 } }, 2);
    ended.data[swinst.WF_TABLE + 3] = 0xFF;
    try t.expect(!callsChord(&ended));

    // byte $08 of 0 is chord 1 in the player, so it reads as 1 here
    const zero = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 0);
    try t.expectEqual(@as(?u8, 1), chordOf(&zero));
}

test "no chord travels without the switch, the call, or content" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F }; // chord 1
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // the switch is off: the byte is left exactly as authored
    var p = plan(&arps, &src, &.{}, false, &out);
    try t.expectEqual(@as(?u8, null), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);

    // the instrument never calls one
    const plain = mkIns(&.{.{ 0x41, 0xA0, 0x00 }}, 1);
    p = plan(&plain, &src, &.{}, true, &out);
    try t.expectEqual(@as(?u8, null), p.chord_src);
    try t.expectEqual(@as(?[]const u8, null), p.chords);

    // the chord it calls is EMPTY at the source
    const empty = [_]u8{ 0x7E, 0x00, 0x04, 0x7F }; // chord 1 empty, 2 has notes
    p = plan(&arps, &empty, &.{}, true, &out);
    try t.expectEqual(@as(?u8, null), p.chord_src);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
}

test "an identical chord is REUSED, not copied" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F }; // their chord 1
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);
    // ours: chord 1 something else, chord 2 the same notes AND terminator
    const dst = [_]u8{ 0x00, 0x03, 0x7E, 0x00, 0x04, 0x07, 0x7F };

    const p = plan(&arps, &src, &dst, true, &out);
    try t.expect(p.reused);
    try t.expectEqual(@as(?u8, 2), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords); // the table stands
    try t.expectEqual(@as(u8, 2), p.inst.data[swinst.OFF_DEF_CHORD]);

    // the same notes under the OTHER terminator are a different chord
    const dst_loop = [_]u8{ 0x00, 0x04, 0x07, 0x7E };
    const p2 = plan(&arps, &src, &dst_loop, true, &out);
    try t.expect(!p2.reused);
    try t.expectEqual(@as(?u8, 2), p2.chord_dst);
}

test "an empty slot takes the chord before the table grows" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // chord 1 is a bare RETURN — a slot, so it takes the import
    const holed = [_]u8{ 0x7E, 0x00, 0x03, 0x7E };
    const p = plan(&arps, &src, &holed, true, &out);
    try t.expectEqual(@as(?u8, 1), p.chord_dst);
    try t.expectEqualSlices(u8, &.{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x03, 0x7E }, p.chords.?);
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);

    // no hole: it appends as the next number
    const packed_two = [_]u8{ 0x00, 0x03, 0x7E, 0x00, 0x05, 0x7E };
    const p2 = plan(&arps, &src, &packed_two, true, &out);
    try t.expectEqual(@as(?u8, 3), p2.chord_dst);
    try t.expectEqualSlices(
        u8,
        &.{ 0x00, 0x03, 0x7E, 0x00, 0x05, 0x7E, 0x00, 0x04, 0x07, 0x7F },
        p2.chords.?,
    );
    try t.expectEqual(@as(u8, 3), p2.inst.data[swinst.OFF_DEF_CHORD]);

    // an empty destination: the chord becomes number 1
    const p3 = plan(&arps, &src, &.{}, true, &out);
    try t.expectEqual(@as(?u8, 1), p3.chord_dst);
    try t.expectEqualSlices(u8, &.{ 0x00, 0x04, 0x07, 0x7F }, p3.chords.?);
}

test "both ceilings refuse the chord and keep the instrument" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // 32 chords, none of them empty and none of them ours
    var full_nums: [64]u8 = undefined;
    for (0..32) |i| {
        full_nums[i * 2] = @intCast(i + 1); // a semitone, so the slot is taken
        full_nums[i * 2 + 1] = 0x7E;
    }
    const p = plan(&arps, &src, &full_nums, true, &out);
    try t.expectEqual(@as(?Full, .numbers), p.full);
    try t.expectEqual(@as(?u8, null), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
    // THE INSTRUMENT STILL LANDS, its byte naming the source's number
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);
    try t.expectEqual(@as(?u8, 1), p.chord_src); // ... and the receipt can say so

    // the 255-byte rail: 31 chords filling 252 bytes, so the number is
    // still free (32) and only the LENGTH byte refuses
    var full_bytes: [252]u8 = undefined;
    for (0..30) |i| { // 30 x (7 entries + terminator) = 240
        for (0..7) |j| full_bytes[i * 8 + j] = @intCast(j + 1);
        full_bytes[i * 8 + 7] = 0x7E;
    }
    for (0..11) |j| full_bytes[240 + j] = @intCast(j + 1); // ... + one of 12
    full_bytes[251] = 0x7E;
    const p2 = plan(&arps, &src, &full_bytes, true, &out);
    try t.expectEqual(@as(?Full, .bytes), p2.full);
    try t.expectEqual(@as(u8, 1), p2.inst.data[swinst.OFF_DEF_CHORD]);
}

test "clear-sky's own bytes: ORGANGLI brings chord 5" {
    // the real 93-byte table (tests/corpus/swm/clear-sky.swm), whose
    // chord 5 is the 14-entry rising run ins 10 arps over
    const src = [_]u8{
        0xFB, 0x00, 0x03, 0x00, 0x07, 0x7F, // 1
        0x00, 0x04, 0x07, 0x09, 0x7F, // 2
        0x00, 0x03, 0x07, 0x0C, 0x03, 0x7F, // 3
        0x00, 0x03, 0x07, 0x0A, 0x7F, // 4
        0x00, 0x00, 0x02, 0x02, 0x05, 0x05, 0x07, 0x09,
        0x0C, 0x0E, 0x12, 0x14, 0x16, 0x18, 0x7E, // 5
        0x00, 0x02, 0x05, 0x07, 0x09, 0x0C, 0x7E, // 6
    };
    // ORGANGLI: WF rows [81 C8 00] [61 7F 00], default chord 5
    const organgli = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x61, 0x7F, 0x00 } }, 5);
    try t.expectEqual(@as(?u8, 5), chordOf(&organgli));

    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // into a session that already has two chords of its own
    const dst = [_]u8{ 0x00, 0x03, 0x07, 0x7E, 0x00, 0x04, 0x7F };
    const p = plan(&organgli, &src, &dst, true, &out);
    try t.expectEqual(@as(?u8, 5), p.chord_src);
    try t.expectEqual(@as(?u8, 3), p.chord_dst);
    try t.expectEqual(@as(u8, 3), p.inst.data[swinst.OFF_DEF_CHORD]);
    try t.expectEqualSlices(u8, &.{
        0x00, 0x03, 0x07, 0x7E, 0x00, 0x04, 0x7F,
        0x00, 0x00, 0x02, 0x02, 0x05, 0x05, 0x07, 0x09,
        0x0C, 0x0E, 0x12, 0x14, 0x16, 0x18, 0x7E,
    }, p.chords.?);
    // ... and the rest of the instrument is untouched: an import is a
    // copy, not a translation
    try t.expectEqualSlices(u8, organgli.data[0..swinst.OFF_DEF_CHORD], p.inst.data[0..swinst.OFF_DEF_CHORD]);
    try t.expectEqualSlices(
        u8,
        organgli.data[swinst.OFF_DEF_CHORD + 1 ..],
        p.inst.data[swinst.OFF_DEF_CHORD + 1 ..],
    );
}

test "the list rows carry the chord cue" {
    // a hand-built module is what the picker reads; chord 2 has notes
    var mod = swmod.SwModule{
        .allocator = t.allocator,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 64,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &.{},
        .patterns = &.{},
        .instruments = undefined,
        .chords = @constCast(&[_]u8{ 0x7E, 0x00, 0x04, 0x07, 0x7F }),
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &.{},
    };
    var insts = [_]Ins{
        mkIns(&.{.{ 0x41, 0xA0, 0x00 }}, 1), // no call
        mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 2), // calls chord 2
        mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1), // calls chord 1 - empty
    };
    mod.instruments = &insts;

    try t.expectEqual(@as(?u8, null), row(&mod, 0).chord);
    const r1 = row(&mod, 1);
    try t.expectEqual(@as(?u8, 2), r1.chord);
    try t.expectEqual(@as(usize, 3), r1.chord_len);
    const r2 = row(&mod, 2);
    try t.expectEqual(@as(?u8, 1), r2.chord);
    try t.expectEqual(@as(usize, 0), r2.chord_len); // nothing to bring
}

test "the picker's list movement" {
    var p = Picker{};
    move(&p, 17, 8, .down);
    try t.expectEqual(@as(usize, 1), p.sel);
    move(&p, 17, 8, .end);
    try t.expectEqual(@as(usize, 16), p.sel);
    try t.expectEqual(@as(usize, 9), p.scroll); // the tail fills the window
    move(&p, 17, 8, .page_up);
    try t.expectEqual(@as(usize, 8), p.sel);
    move(&p, 17, 8, .home);
    try t.expectEqual(@as(usize, 0), p.sel);
    try t.expectEqual(@as(usize, 0), p.scroll);
    // a one-entry module never scrolls
    var q = Picker{};
    move(&q, 1, 8, .down);
    try t.expectEqual(@as(usize, 0), q.sel);
    try t.expectEqual(@as(usize, 0), q.scroll);
}
