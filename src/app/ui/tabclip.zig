//! ONE TABLE OF A SID INSTRUMENT, COPIED (XXXIV.3c, m64: *"Be able to copy
//! individual tables: pulse table, filter table, chord table, and paste each
//! of them"*) — ALT+C / ALT+P with the cursor IN a table or on a chord. What a
//! copy holds and what a paste will do; `insclip.zig` is its twin for a whole
//! instrument, `swland.zig` lands it, `clipitem.zig` writes it.
//!
//! THE CURSOR SAYS WHICH (`hud.State.part`): in the WF/ARP, pulse or filter
//! table that table, on the chord that chord, anywhere else the instrument.
//! ALT+P takes at any place exactly what ALT+C copies there.
//!
//! A TABLE IS NOT ITS BYTES. A jump and the gate-off are offsets from the
//! INSTRUMENT's start, so they travel as ROWS of the table and become offsets
//! again where they land (`swiedit.rowOf`, `swiedit.replaceTable`).
//!
//! THE CHORD TRAVELS with a WF/ARP table that calls one, and by the
//! instrument's own rule (`insclip.planChord`). The number it calls stands in
//! the HEADER of the instrument, so the paste writes it there. A table that
//! calls none leaves that field alone.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const swiedit = @import("swiedit.zig");
const chordedit = @import("chordedit.zig");
const insclip = @import("insclip.zig");
const insimport = @import("insimport.zig");

const Ins = swinst.SwInstrument;
const Allocator = std.mem.Allocator;

/// The parts of a SID instrument that can be copied alone.
pub const Part = enum {
    wf,
    pulse,
    filter,
    chord,

    /// The table's pane in the editor; null = the chord, which has its own.
    pub fn pane(self: Part) ?swiedit.Pane {
        return switch (self) {
            .wf => .wf,
            .pulse => .pw,
            .filter => .flt,
            .chord => null,
        };
    }

    pub fn of(p: swiedit.Pane) ?Part {
        return switch (p) {
            .header => null,
            .wf => .wf,
            .pw => .pulse,
            .flt => .filter,
        };
    }

    /// As every receipt names it.
    pub fn word(self: Part) []const u8 {
        return switch (self) {
            .wf => "WF/ARP",
            .pulse => "PULSE",
            .filter => "FILTER",
            .chord => "CHORD",
        };
    }

    /// Where a paste of it goes, in m64's words: "paste on pulse table".
    pub fn place(self: Part) []const u8 {
        return switch (self) {
            .wf => "WF/ARP table",
            .pulse => "pulse table",
            .filter => "filter table",
            .chord => "chord table",
        };
    }
};

/// The most rows a table can have: the other two empty.
pub const MAX_ROWS = (swiedit.MAX_INST_SIZE - swinst.WF_TABLE - 2) / 3;

pub const Table = struct {
    rows: []const swiedit.Row = &.{},
    /// Where a released note goes on: null = unused, a row, or `rows.len` =
    /// the end mark.
    gate: ?u8 = null,
    /// The header's chord number, when a row of this table calls a chord ...
    calls: ?u8 = null,
    /// ... and that chord, as it was where it was copied.
    chord: ?insclip.Chord = null,
};

pub const Chord = struct {
    entries: []const u8 = &.{},
    /// `chordedit.RETURN` or `.LOOP`.
    term: u8 = chordedit.RETURN,
};

pub const Held = union(enum) { table: Table, chord: Chord };

pub const CopyError = error{Empty} || Allocator.Error;

/// The table under the cursor, everything it holds in `a`.
pub fn copyTable(a: Allocator, inst: *const Ins, p: swiedit.Pane, chords: []const u8) CopyError!Table {
    const n = swiedit.rowCount(inst, p);
    if (n == 0) return error.Empty;
    const rows = try a.alloc(swiedit.Row, n);
    for (rows, 0..) |*r, i| r.* = swiedit.rowOf(inst, p, i);
    var out = Table{ .rows = rows };
    if (swiedit.gateoffRow(inst, p)) |g| out.gate = @intCast(g);
    if (p == .wf and insimport.callsChord(inst)) {
        out.calls = inst.data[swinst.OFF_DEF_CHORD];
        out.chord = try insclip.chordOf(a, inst, chords);
    }
    return out;
}

pub fn copyChord(a: Allocator, chords: []const u8, num: u8) CopyError!Chord {
    const v = chordedit.view(chords, num);
    if (v.entries.len == 0) return error.Empty;
    return .{ .entries = try a.dupe(u8, v.entries), .term = v.term };
}

/// The instrument with this table in place of its own, as a whole one that
/// brings a chord: `insclip.planChord` decides about that. It names the
/// number the chord had where it was copied.
pub fn landTable(inst: *const Ins, p: swiedit.Pane, tab: *const Table) swiedit.EditError!insclip.Sw {
    var out = try swiedit.replaceTable(inst, p, tab.rows, tab.gate);
    if (tab.calls) |c| out.data[swinst.OFF_DEF_CHORD] = c;
    return .{ .inst = out, .chord = tab.chord };
}

/// A table's rows as the editor prints them: `88 00 00  FE 01 00`. Whole
/// rows, as many as fit.
pub fn rowsText(inst: *const Ins, p: swiedit.Pane, buf: []u8) []const u8 {
    var n: usize = 0;
    for (0..swiedit.rowCount(inst, p)) |r| {
        const s = std.fmt.bufPrint(buf[n..], "{s}{X:0>2} {X:0>2} {X:0>2}", .{
            if (n > 0) @as([]const u8, ROW_GAP) else "",
            swiedit.shown(inst, p, r, 0),
            swiedit.shown(inst, p, r, 1),
            swiedit.shown(inst, p, r, 2),
        }) catch break;
        n += s.len;
    }
    return buf[0..n];
}

/// A chord's notes the way its pane counts them: `+0 +4 +7 -5`.
pub fn chordText(c: *const Chord, buf: []u8) []const u8 {
    var n: usize = 0;
    for (c.entries) |e| {
        const s = chordedit.semitones(e);
        const w = std.fmt.bufPrint(buf[n..], "{s}{c}{d}", .{
            if (n > 0) @as([]const u8, " ") else "", @as(u8, if (s < 0) '-' else '+'), @abs(s),
        }) catch break;
        n += w.len;
    }
    return buf[0..n];
}

const ROW_GAP = "  ";

/// As much of such a text as fits `room` without a row or a note cut in half.
pub fn whole(part: Part, s: []const u8, room: usize) []const u8 {
    if (s.len <= room) return s;
    const gap: []const u8 = if (part == .chord) " " else ROW_GAP;
    return s[0 .. std.mem.lastIndexOf(u8, s[0..@min(room + gap.len, s.len)], gap) orelse 0];
}

/// Can the paste walk it? What a stored item has to be asked, whoever wrote it.
pub fn sound(h: *const Held) bool {
    switch (h.*) {
        .table => |*x| {
            if (x.rows.len == 0 or x.rows.len > MAX_ROWS) return false;
            if (x.gate) |g| if (g > x.rows.len) return false;
            for (x.rows) |r| if (r.jump and (r.b[0] != swiedit.JUMP or r.b[1] > x.rows.len)) return false;
            const c = x.chord orelse return true;
            return c.num >= 1 and c.num <= chordedit.MAX_CHORD and chordSound(c.entries, c.term);
        },
        .chord => |*c| return c.entries.len > 0 and chordSound(c.entries, c.term),
    }
}

fn chordSound(entries: []const u8, term: u8) bool {
    if (term != chordedit.RETURN and term != chordedit.LOOP) return false;
    for (entries) |e| if (e == chordedit.RETURN or e == chordedit.LOOP) return false;
    return entries.len < swmod.CHORDS_CAP;
}

// ------------------------------------------------------------------ tests

const t = std.testing;
const loadTune = swiedit.loadTune;
const swiwriter = duet.sid.swiwriter;

/// What a table MEANS, whatever stands before it in the instrument.
const Meaning = struct {
    rows: [MAX_ROWS]swiedit.Row = @splat(.{}),
    n: usize = 0,
    gate: ?usize = null,

    fn of(inst: *const Ins, p: swiedit.Pane) Meaning {
        var m = Meaning{ .n = swiedit.rowCount(inst, p), .gate = swiedit.gateoffRow(inst, p) };
        for (m.rows[0..m.n], 0..) |*r, i| r.* = swiedit.rowOf(inst, p, i);
        return m;
    }
};

/// Is it an instrument at all: SID-Wizard's own format takes it and gives it
/// back, and every table ends in its mark.
fn expectWellFormed(inst: *const Ins) !void {
    const bytes = try swiwriter.write(t.allocator, inst);
    defer t.allocator.free(bytes);
    try t.expectEqualDeep(inst.*, try swinst.parseSwiFile(bytes));
    for (swiedit.TABLES) |p| try t.expectEqual(@as(u8, 0xFF), inst.data[swiedit.tableEnd(inst, p)]);
}

/// The fields on top: no table and no paste touches them. The chord number is
/// `chord` where the pasted table calls one.
fn expectSameTop(a: *const Ins, b: *const Ins, chord: ?u8) !void {
    try t.expectEqualSlices(u8, &a.name, &b.name);
    for (0..swinst.WF_TABLE) |i| switch (i) {
        swinst.OFF_PW_PTR, swinst.OFF_FLT_PTR, swinst.OFF_GATEOFF_WF, swinst.OFF_GATEOFF_PW, swinst.OFF_GATEOFF_FLT => {},
        swinst.OFF_DEF_CHORD => try t.expectEqual(chord orelse a.data[i], b.data[i]),
        else => try t.expectEqual(a.data[i], b.data[i]),
    };
}

test "XXXIV.3c: every table of three tunes onto every instrument of them, and back" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: std.ArrayList(struct { inst: Ins, tab: [3]?Table }) = .{};
    // release rows and end marks, chords, a jump that leaves its table
    for ([_][]const u8{ "euphoria.swm", "cloudlessr.swm", "samar20-out.swm" }) |name| {
        var pb: [64]u8 = undefined;
        const sm = try loadTune(try std.fmt.bufPrint(&pb, "tests/corpus/swm/{s}", .{name}));
        defer sm.deinit();
        for (sm.instruments[0..sm.instrumentCount()]) |*i| {
            if (i.isBlank()) continue;
            var x = [3]?Table{ null, null, null };
            for (swiedit.TABLES, &x) |p, *tab| tab.* = copyTable(a, i, p, sm.chords) catch |err| switch (err) {
                error.Empty => null,
                else => return err,
            };
            try all.append(a, .{ .inst = i.*, .tab = x });
        }
    }
    var pasted: usize = 0;
    for (all.items) |*src| for (swiedit.TABLES, src.tab) |p, tab| {
        const x = tab orelse continue;
        for (all.items) |*dst| {
            const sw = landTable(&dst.inst, p, &x) catch |err| {
                try t.expectEqual(error.InstrumentFull, err);
                try t.expect(swiedit.sizeWith(&dst.inst, p, x.rows.len) > swiedit.MAX_INST_SIZE);
                continue;
            };
            const got = &sw.inst;
            pasted += 1;
            try expectWellFormed(got);
            try expectSameTop(&dst.inst, got, x.calls);
            for (swiedit.TABLES) |tp| try t.expectEqualDeep(
                Meaning.of(if (tp == p) &src.inst else &dst.inst, tp),
                Meaning.of(got, tp),
            );
            // and its own table back: the instrument it was. Only the chord
            // number a table called stays, where the old one calls none and
            // so says nothing about it
            const i = std.mem.indexOfScalar(swiedit.Pane, &swiedit.TABLES, p).?;
            var back = if (dst.tab[i]) |*own|
                (try landTable(got, p, own)).inst
            else
                try swiedit.replaceTable(got, p, &.{}, if (swiedit.gateoffRow(&dst.inst, p)) |_| 0 else null);
            if (dst.tab[i] == null or dst.tab[i].?.calls == null)
                back.data[swinst.OFF_DEF_CHORD] = dst.inst.data[swinst.OFF_DEF_CHORD];
            try t.expectEqualDeep(dst.inst, back);
        }
    };
    try t.expect(pasted > 4000);
}

test "XXXIV.3c: a jump travels as a row, a halt and a target outside as they stand" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a pulse table behind one WF row, and the same behind four
    var src = swiedit.blank();
    for (0..4) |_| src = try swiedit.insertRow(&src, .pw, 0);
    const base = swiedit.tableBase(&src, .pw);
    src.data[base..][0..12].* = .{ 0x88, 0x00, 0x00, 0xFE, base + 6, 0x00, 0xFE, 0xD0, 0x00, 0xFE, base + 12, 0x07 };
    const tab = try copyTable(a, &src, .pw, &.{});
    try t.expectEqualDeep(&[_]swiedit.Row{
        .{ .b = .{ 0x88, 0x00, 0x00 } },
        .{ .b = .{ 0xFE, 2, 0x00 }, .jump = true },
        .{ .b = .{ 0xFE, 0xD0, 0x00 } }, // the halt
        .{ .b = .{ 0xFE, 4, 0x07 }, .jump = true }, // the end mark
    }, tab.rows);
    var dst = swiedit.blank();
    for (0..3) |_| dst = try swiedit.insertRow(&dst, .wf, 0);
    const got = (try landTable(&dst, .pw, &tab)).inst;
    const b = swiedit.tableBase(&got, .pw);
    try t.expectEqual(base + 9, b);
    try t.expectEqualSlices(u8, &.{ 0x88, 0x00, 0x00, 0xFE, b + 6, 0x00, 0xFE, 0xD0, 0x00, 0xFE, b + 12, 0x07, 0xFF }, got.data[b..][0..13]);

    // cloudlessr.swm W14 jumps to $00, the instrument's own first byte
    const sm = try loadTune("tests/corpus/swm/cloudlessr.swm");
    defer sm.deinit();
    const w14 = &sm.instruments[0x13];
    var found: usize = 0;
    for (swiedit.TABLES) |p| for (0..swiedit.rowCount(w14, p)) |r| {
        const raw = w14.data[swiedit.rowOffset(w14, p, r)..][0..3];
        if (raw[0] != swiedit.JUMP or raw[1] != 0) continue;
        found += 1;
        const x = try copyTable(a, w14, p, sm.chords);
        try t.expectEqualDeep(swiedit.Row{ .b = raw.* }, x.rows[r]);
        const there = (try landTable(&dst, p, &x)).inst;
        try t.expectEqualSlices(u8, raw, there.data[swiedit.rowOffset(&there, p, r)..][0..3]);
        // ... and where it is not the pasted table, but stands behind one
        const longer = try swiedit.replaceTable(w14, if (p == .wf) .pw else .wf, &(.{swiedit.Row{}} ** 9), null);
        try t.expectEqualSlices(u8, raw, longer.data[swiedit.rowOffset(&longer, p, r)..][0..3]);
    };
    try t.expectEqual(@as(usize, 1), found);
}

test "XXXIV.3c: the gate-off comes along: unused, a row, the end mark" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]swiedit.Row{ .{ .b = .{ 0x90, 0x20, 0 } }, .{ .b = .{ 0x10, 0x02, 0 } }, .{ .b = .{ 0x08, 0xFE, 0 } } };
    var dst = swiedit.blank();
    for (0..2) |_| dst = try swiedit.insertRow(&dst, .flt, 0);
    dst.data[swinst.OFF_GATEOFF_FLT] = swiedit.rowOffset(&dst, .flt, 1);
    for ([_]?u8{ null, 0, 2, 3 }) |gate| {
        const src = try swiedit.replaceTable(&swiedit.blank(), .flt, &rows, gate);
        const tab = try copyTable(a, &src, .flt, &.{});
        try t.expectEqual(gate, tab.gate);
        const got = (try landTable(&dst, .flt, &tab)).inst;
        try t.expectEqual(if (gate) |g| swiedit.tableBase(&got, .flt) + 3 * g else 0, got.data[swinst.OFF_GATEOFF_FLT]);
    }
    // euphoria W08: the note rings on after its release. In the byte: the
    // end mark of THIS instrument, wherever that is
    const sm = try loadTune("tests/corpus/swm/euphoria.swm");
    defer sm.deinit();
    const mel = try copyTable(a, &sm.instruments[7], .wf, sm.chords);
    try t.expectEqual(@as(?u8, 1), mel.gate);
    try t.expectEqual(@as(usize, 1), mel.rows.len);
    try t.expect(insclip.bringsChord(mel.chord));
    const got = (try landTable(&sm.instruments[4], .wf, &mel)).inst;
    try t.expectEqual(swiedit.tableEnd(&got, .wf), got.data[swinst.OFF_GATEOFF_WF]);
    // the pulse table beside it had one on ITS end mark
    var both = sm.instruments[7];
    both.data[swinst.OFF_GATEOFF_PW] = swiedit.tableEnd(&both, .pw);
    both = try swiedit.replaceTable(&both, .wf, &rows, 3);
    try t.expectEqual(swiedit.tableEnd(&both, .pw), both.data[swinst.OFF_GATEOFF_PW]);
    // an empty table copies nothing
    try t.expectError(error.Empty, copyTable(a, &swiedit.blank(), .pw, &.{}));
}

test "XXXIV.3c: full to the last row, and one byte over" {
    // three end marks and rows of three: 117 bytes is the last size there
    // is, and the next one is one byte over the 119
    const many: [MAX_ROWS + 1]swiedit.Row = @splat(.{ .b = .{ 1, 2, 3 } });
    var x = swiedit.blank();
    x = try swiedit.replaceTable(&x, .wf, &.{}, null);
    for (swiedit.TABLES) |p| {
        const full = try swiedit.replaceTable(&x, p, many[0..MAX_ROWS], MAX_ROWS);
        try t.expectEqual(@as(u8, 117), full.size);
        try t.expectEqual(full.size, @as(u8, @intCast(swiedit.sizeWith(&x, p, MAX_ROWS))));
        try expectWellFormed(&full);
        try t.expectError(error.InstrumentFull, swiedit.replaceTable(&x, p, &many, null));
        try t.expectEqual(@as(usize, 1), swiedit.sizeWith(&x, p, many.len) - swiedit.MAX_INST_SIZE);
        // ... and a full one still takes a table that is no longer than its own
        try t.expectEqualDeep(full, try swiedit.replaceTable(&full, p, many[0..MAX_ROWS], MAX_ROWS));
        try t.expectEqualDeep(x, try swiedit.replaceTable(&full, p, &.{}, null));
    }
}

test "XXXIV.3c: a chord's copy, and what the two look like as text" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = [_]u8{ 0x00, 0x04, 0x07, 0xFB, 0x7F, 0x7E, 0x0C, 0x7E };
    const c = try copyChord(a, &table, 1);
    try t.expectEqual(chordedit.LOOP, c.term);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("+0 +4 +7 -5", chordText(&c, &buf));
    try t.expectError(error.Empty, copyChord(a, &table, 2)); // it is there and has no notes
    try t.expectError(error.Empty, copyChord(a, &table, 9)); // it is not there

    // as the editor prints them: the jump's target is a row
    var src = try swiedit.replaceTable(&swiedit.blank(), .pw, &.{
        .{ .b = .{ 0x88, 0x10, 0x00 } }, .{ .b = .{ 0x20, 0xF0, 0x00 } }, .{ .b = .{ 0xFE, 1, 0x00 }, .jump = true },
    }, null);
    const text = rowsText(&src, .pw, &buf);
    try t.expectEqualStrings("88 10 00  20 F0 00  FE 01 00", text);
    try t.expectEqualStrings("88 10 00  20 F0 00", rowsText(&src, .pw, buf[0..27]));
    try t.expectEqualStrings("88 10 00  20 F0 00  FE 01 00", whole(.pulse, text, 28));
    // nothing is cut in half
    const again = rowsText(&src, .pw, &buf);
    try t.expectEqualStrings("88 10 00  20 F0 00", whole(.pulse, again, 27));
    try t.expectEqualStrings("88 10 00", whole(.pulse, again, 8));
    try t.expectEqualStrings("", whole(.pulse, again, 7));
    try t.expectEqualStrings("+0 +4", whole(.chord, "+0 +4 +7 -5", 7));
    try t.expectEqualStrings("+0 +4 +7", whole(.chord, "+0 +4 +7 -5", 8));

    // a stored item the paste could not walk
    const row = [_]swiedit.Row{.{ .b = .{ 0xFE, 2, 0 }, .jump = true }};
    for ([_]Held{
        .{ .table = .{} },
        .{ .table = .{ .rows = &row } }, // a jump past the end mark
        .{ .table = .{ .rows = &.{.{}}, .gate = 2 } },
        .{ .table = .{ .rows = &(.{swiedit.Row{}} ** (MAX_ROWS + 1)) } },
        .{ .table = .{ .rows = &.{.{}}, .chord = .{ .num = 0, .exists = true, .entries = &.{1}, .term = 0x7F } } },
        .{ .chord = .{} },
        .{ .chord = .{ .entries = &.{ 1, 0x7F, 2 } } },
        .{ .chord = .{ .entries = &.{1}, .term = 3 } },
    }) |h| try t.expect(!sound(&h));
    try t.expect(sound(&.{ .chord = c }));
}
