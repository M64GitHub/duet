//! The tests of swinst, swmod, swplayer and swvoice that read files: the
//! instruments and tunes of `testfiles.zig`. They stand here because those
//! files, with swtables, import nothing but std and each other, so that another
//! program can take the five and build them.

const std = @import("std");
const swinst = @import("swinst.zig");
const swmod = @import("swmod.zig");
const swplayer = @import("swplayer.zig");
const swvoice = @import("swvoice.zig");
const testfiles = @import("testfiles.zig");

// ---------------------------------------------------------- the instruments

fn expectParses(set: testfiles.Set) !void {
    const gpa = std.testing.allocator;
    var walk = try set.open(gpa);
    defer walk.close();
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        const inst = swinst.parseSwiFile(f.bytes) catch |err| {
            std.debug.print("FAILED {s}: {}\n", .{ f.name, err });
            return err;
        };
        // every parsed instrument walks its three tables cleanly
        _ = inst.wfTable();
        _ = inst.pwTable();
        _ = inst.fltTable();
        try std.testing.expect(inst.wfTable().len >= 1); // all corpus files have WF rows
    }
}

test "corpus: m64's instruments and the named ones parse with valid structure" {
    for ([_]testfiles.Set{ testfiles.M64_INS, testfiles.NAMED_INS }) |set| try expectParses(set);
}

test "corpus: all 324 of SID-Wizard's instruments parse with valid structure" {
    try expectParses(testfiles.ALL_INS);
}

test "bass-drum.swi decodes to the researched values" {
    const inst = try testfiles.instrument(std.testing.allocator, "bass-drum");

    try std.testing.expectEqualStrings("DRUMBASS", inst.nameTrim());
    try std.testing.expectEqual(@as(u8, 0x1A), inst.byte(swinst.OFF_CTRL));
    const c = inst.ctrl();
    try std.testing.expectEqual(@as(u2, 2), c.hr_timer);
    try std.testing.expectEqual(@as(u1, 0), c.staccato);
    try std.testing.expectEqual(@as(u1, 1), c.frame1_wf);
    try std.testing.expectEqual(@as(u2, 1), c.vib_type);
    try std.testing.expectEqual(@as(u8, 0x0F), inst.byte(swinst.OFF_HR_AD));
    try std.testing.expectEqual(@as(u8, 0xF0), inst.byte(swinst.OFF_HR_SR));
    try std.testing.expectEqual(@as(u8, 0x0D), inst.byte(swinst.OFF_AD));
    try std.testing.expectEqual(@as(u8, 0x83), inst.byte(swinst.OFF_SR));
    try std.testing.expectEqual(@as(i8, -36), inst.octaveShift());
    try std.testing.expectEqual(@as(usize, 4), inst.wfTable().len);
    try std.testing.expectEqual(@as(usize, 3), inst.pwTable().len);
    try std.testing.expectEqual(@as(usize, 5), inst.fltTable().len);
    // first WF row: waveform $81 (noise+gate), absolute-ish arp $D4, no detune
    const wf0 = inst.wfTable()[0];
    try std.testing.expectEqual(@as(u8, 0x81), wf0[0]);
    try std.testing.expectEqual(@as(u8, 0xD4), wf0[1]);
    // pulse row 0: set PW $800
    const pw0 = inst.pwTable()[0];
    try std.testing.expectEqual(@as(u8, 0x88), pw0[0]);
    // terminator restored at [size]
    try std.testing.expectEqual(@as(u8, 0xFF), inst.byte(inst.size));
}

// ---------------------------------------------------------------- the tunes

/// How many tunes a set has for one, two, three and four chips, and how many
/// with more than one subtune.
const Census = struct { chips: [swmod.MAX_CHIPS]usize = @splat(0), multi_subtune: usize = 0 };

fn expectLoads(set: testfiles.Set, seen: *Census) !void {
    const gpa = std.testing.allocator;
    var walk = try set.open(gpa);
    defer walk.close();
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        const mod = swmod.load(gpa, f.bytes) catch |err| {
            std.debug.print("FAILED to load {s}: {}\n", .{ f.name, err });
            return err;
        };
        defer mod.deinit();
        try std.testing.expect(swmod.isModuleName(f.name));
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
    try std.testing.expectEqual([swmod.MAX_CHIPS]usize{ 10, 2, 1, 1 }, named.chips);
    var m64 = Census{};
    try expectLoads(testfiles.M64_TUNES, &m64);
}

test "corpus: every one of SID-Wizard's 70 example tunes loads with sane structure" {
    var seen = Census{};
    try expectLoads(testfiles.ALL_TUNES_AND_ONE, &seen);
    try std.testing.expectEqual([swmod.MAX_CHIPS]usize{ 63, 3, 4, 1 }, seen.chips);
    // ... AND THE CORPUS CAN SEE A SECOND SUBTUNE AT ALL (s78): nothing in
    // the loader's subtune arithmetic has another witness out of a file.
    try std.testing.expectEqual(@as(usize, 9), seen.multi_subtune);
}

// --------------------------------------------------------------- the player

const CountingEngine = struct {
    writes: u32 = 0,
    pub fn write(self: *CountingEngine, _: usize, _: u8, _: u8) void {
        self.writes += 1;
    }
};

fn expectRuns(set: testfiles.Set) !void {
    const gpa = std.testing.allocator;
    var walk = try set.open(gpa);
    defer walk.close();
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        if (!std.mem.endsWith(u8, f.name, ".swm")) continue;
        const mod = try swmod.load(gpa, f.bytes);
        defer mod.deinit();
        var p = swplayer.SwPlayer.init(mod, 0);
        p.playing.store(true, .release);
        var fe = CountingEngine{};
        var i: u32 = 0;
        const calls = 500 * @as(u32, mod.header.fspeed);
        while (i < calls) : (i += 1) p.playerCall(&fe);
        try std.testing.expect(fe.writes > 1000);
    }
}

test "the named tunes and m64's run 10s without tripping safety checks" {
    for ([_]testfiles.Set{ testfiles.NAMED_TUNES, testfiles.M64_TUNES }) |set| try expectRuns(set);
}

test "SID-Wizard's example tunes run 10s without tripping safety checks" {
    try expectRuns(testfiles.ALL_TUNES_AND_ONE);
}

// ---------------------------------------------------------------- the voice

// a voice's registers
const R_FREQ_LO = 0;
const R_FREQ_HI = 1;
const R_CTRL = 4;
const R_AD = 5;
const R_SR = 6;

const CaptureSink = struct {
    regs: [32]u8 = @splat(0),
    pub fn vwrite(self: *CaptureSink, voice: u8, reg: u8, val: u8) void {
        self.regs[voice * 7 + reg] = val;
    }
    pub fn write(self: *CaptureSink, reg: u8, val: u8) void {
        self.regs[reg] = val;
    }
};

test "note start writes ADSR + frame-1 waveform, tables start next frame" {
    const inst_ = try testfiles.instrument(std.testing.allocator, "bass-drum");
    var chip = swvoice.SwChip{};
    var sink = CaptureSink{};

    const note: u8 = 0x30 + 12; // something mid-range; octave shift lands it low
    chip.voices[0].noteStart(&chip, &sink, 0, note, 0, &inst_, true);
    chip.voices[0].writeWaveOnly(&sink, 0);
    // frame1 waveform (ctrl bit3 set on bass-drum) written to CTRL: its $00 plays as $09
    try std.testing.expectEqual(@as(u8, 0x00), inst_.byte(swinst.OFF_FRAME1_WF));
    try std.testing.expectEqual(@as(u8, 0x09), sink.regs[R_CTRL]);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_AD), sink.regs[R_AD]);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_SR), sink.regs[R_SR]);
    // dpitch = note + octave shift (-36)
    try std.testing.expectEqual(note -% 36, chip.voices[0].dpitch);
    // WF table parked at row 0, first-frame marker set
    try std.testing.expectEqual(@as(u8, swinst.WF_TABLE), chip.voices[0].wft_pos);
    try std.testing.expectEqual(@as(u8, 0xFF), chip.voices[0].arp_scnt);

    // next frame: full chain — WF row 0 must land waveform + real pitch
    chip.voices[0].tickFull(&chip, &sink, 0);
    chip.writeCommon(&sink);
    const wf0 = inst_.wfTable()[0];
    try std.testing.expectEqual(wf0[0], sink.regs[R_CTRL]); // $81 noise+gate
    try std.testing.expect(sink.regs[R_FREQ_HI] != 0 or sink.regs[R_FREQ_LO] != 0);
}

test "a first-frame waveform of 00 plays as 09, and only where it is switched on" {
    var i = try testfiles.instrument(std.testing.allocator, "bass-drum");
    const ctrl = i.data[swinst.OFF_CTRL];
    for ([_]struct { wf: u8, on: bool, plays: u8 }{
        .{ .wf = 0x00, .on = true, .plays = 0x09 },
        .{ .wf = 0x01, .on = true, .plays = 0x01 },
        .{ .wf = 0x81, .on = true, .plays = 0x81 },
        .{ .wf = 0x00, .on = false, .plays = 0x40 }, // the note before it stands there
        .{ .wf = 0x09, .on = false, .plays = 0x40 },
    }) |c| {
        i.data[swinst.OFF_FRAME1_WF] = c.wf;
        i.data[swinst.OFF_CTRL] = if (c.on) ctrl | 8 else ctrl & ~@as(u8, 8);
        var chip = swvoice.SwChip{};
        var sink = CaptureSink{};
        chip.voices[0].wf_ghost = 0x40;
        chip.voices[0].noteStart(&chip, &sink, 0, 0x3C, 0, &i, true);
        chip.voices[0].writeWaveOnly(&sink, 0);
        try std.testing.expectEqual(c.plays, sink.regs[R_CTRL]);
        try std.testing.expectEqual(c.wf, i.data[swinst.OFF_FRAME1_WF]);
    }
}

fn expectGateOffRedirects(inst: *const swinst.SwInstrument) !void {
    var chip = swvoice.SwChip{};
    var sink = CaptureSink{};
    chip.voices[0].noteStart(&chip, &sink, 0, 0x20, 0, inst, true);
    chip.voices[0].tickFull(&chip, &sink, 0);
    chip.voices[0].gateOff(&chip, 0);
    try std.testing.expectEqual(inst.byte(swinst.OFF_GATEOFF_WF), chip.voices[0].wft_pos);
    try std.testing.expectEqual(@as(u8, 0xFF), chip.voices[0].ptn_gate); // gate NOT masked
}

test "gate off with gate-off pointers redirects tables, keeps gate (Q-2)" {
    const bell = try testfiles.instrument(std.testing.allocator, "bell-glassy");
    try std.testing.expect(bell.byte(swinst.OFF_GATEOFF_WF) != 0); // SID-Wizard saved it so
    try expectGateOffRedirects(&bell);
    var inst = try testfiles.instrument(std.testing.allocator, "bass-drum");
    for (1..inst.wfTable().len + 1) |row| { // the end mark is a target, too
        inst.data[swinst.OFF_GATEOFF_WF] = @intCast(swinst.WF_TABLE + 3 * row);
        try expectGateOffRedirects(&inst);
    }
}

test "gate off: every one of SID-Wizard's instruments with a WF gate-off pointer" {
    const gpa = std.testing.allocator;
    var walk = try testfiles.ALL_INS.open(gpa);
    defer walk.close();
    var found: usize = 0;
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        const inst = try swinst.parseSwiFile(f.bytes);
        if (inst.byte(swinst.OFF_GATEOFF_WF) == 0) continue;
        found += 1;
        try expectGateOffRedirects(&inst);
    }
    try std.testing.expect(found > 0);
}
