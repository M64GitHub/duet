//! Loader tests over the on-disk corpus. Run via `zig build test`
//! (cwd = project root; corpus lives in tests/corpus/).

const std = @import("std");
const loader = @import("loader.zig");
const itf = @import("format.zig");
const writer = @import("writer.zig");
const foreign = @import("foreign.zig");

test {
    _ = @import("writer.zig"); // round-trip corpus tests live there
}

/// Every `.it` of a folder, loaded, with the invariants every module holds.
fn loadsWhole(dir: std.fs.Dir, dirpath: []const u8) !usize {
    const gpa = std.testing.allocator;
    var total: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".it")) continue;
        const bytes = try dir.readFileAlloc(gpa, e.name, 64 << 20);
        defer gpa.free(bytes);
        const mod = loader.load(gpa, bytes) catch |err| {
            std.debug.print("FAILED to load {s}/{s}: {}\n", .{ dirpath, e.name, err });
            return err;
        };
        defer mod.deinit();
        // basic invariants on every module
        try std.testing.expect(mod.patternCount() > 0 or mod.orders.len > 0);
        for (mod.samples) |s| {
            try std.testing.expectEqual(
                @as(usize, s.length) * s.channels,
                s.data.len,
            );
            if (s.flags.loop) try std.testing.expect(s.loop_end <= s.length);
        }
        total += 1;
    }
    return total;
}

test "entire corpus loads" {
    var total: usize = 0;
    for ([_][]const u8{ "tests/corpus/inst", "gallery/it" }) |dirpath| {
        var dir = try std.fs.cwd().openDir(dirpath, .{ .iterate = true });
        defer dir.close();
        total += try loadsWhole(dir, dirpath);
    }
    // 39 inst + the gallery's 7 by other musicians (OpenMPT and Impulse Tracker files)
    try std.testing.expectEqual(@as(usize, 46), total); // +inst/midi-macros, and gallery/it for the foreign ones that moved out; +inst/glissando-snap, +inst/tremor, +inst/tremor-oldfx, +inst/note-cut-sc0 s165; +inst/dxy-both, +inst/retrig-y0, +inst/offset-past-end, +inst/amiga-porta-top, +inst/d0f-first-tick s161; +inst/s78-env-on s158; +inst/mono-flag{,-stereo} s153
}

test "OpenMPT's 140 player tests load (skips without local/_corpus/openmpt-tests)" {
    // the widest third-party gate the loader has: 140 modules written to
    // break a player (s147, XXV.j THE CONFORMANCE SUITE)
    var dir = try foreign.open("openmpt-tests");
    defer dir.close();
    try std.testing.expectEqual(@as(usize, foreign.OPENMPT_TESTS), try loadsWhole(dir, "openmpt-tests"));
}

test "the scene modules load (skips without local/_corpus/classics)" {
    var classics = try foreign.open("classics");
    defer classics.close();
    try std.testing.expectEqual(@as(usize, foreign.CLASSICS), try loadsWhole(classics, "classics"));
    var fx = try foreign.open("fx");
    defer fx.close();
    try std.testing.expectEqual(@as(usize, foreign.FX), try loadsWhole(fx, "fx"));
}

test "semantics.it — the mkit cross-check: two implementations, one meaning" {
    // tools/mkit.py (Python) authored this file; the loader (Zig) parses
    // it. They are INDEPENDENT implementations of ITTECH's instrument
    // block, so field-by-field agreement here catches the shared
    // misreadings a write(load(f)) round trip is structurally blind to.
    // Change tools/mkit.py inst_corpus() and this test together, or not
    // at all.
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/semantics.it", 16 << 20);
    defer gpa.free(bytes);
    const mod = try loader.load(gpa, bytes);
    defer mod.deinit();

    try std.testing.expect(mod.flags.instruments);
    try std.testing.expectEqual(@as(usize, 1), mod.instrumentCount());
    const ins = &mod.instruments[0];
    try std.testing.expectEqualStrings("SEMANTICS PROBE ALPHA", ins.name);
    try std.testing.expectEqualStrings("probe.iti", ins.filename);
    try std.testing.expectEqual(@as(u8, 2), ins.nna); // note off
    try std.testing.expectEqual(@as(u8, 1), ins.dct); // note
    try std.testing.expectEqual(@as(u8, 2), ins.dca); // fade
    try std.testing.expectEqual(@as(u32, 37 << 5), ins.fadeout); // file 37, <<5
    try std.testing.expectEqual(@as(i8, -7), ins.pps);
    try std.testing.expectEqual(@as(u8, 48), ins.ppc);
    try std.testing.expectEqual(@as(u8, 99), ins.global_vol);
    try std.testing.expectEqual(@as(u8, 0x80 | 20), ins.default_pan);
    try std.testing.expectEqual(@as(u8, 13), ins.rand_vol);
    try std.testing.expectEqual(@as(u8, 27), ins.rand_pan);
    try std.testing.expectEqual(@as(u8, 0xBC), ins.filter_cutoff);
    try std.testing.expectEqual(@as(u8, 0x89), ins.filter_resonance);
    try std.testing.expectEqual(@as(u8, 5), ins.midi_chan);
    try std.testing.expectEqual(@as(u8, 17), ins.midi_prog);
    try std.testing.expectEqual(@as(u16, 0x0203), ins.midi_bank);

    // note map: identity onto sample 1, except 60..71 -> octave down, sample 2
    try std.testing.expectEqual(itf.NoteMapEntry{ .note = 59, .sample = 1 }, ins.note_map[59]);
    try std.testing.expectEqual(itf.NoteMapEntry{ .note = 48, .sample = 2 }, ins.note_map[60]);
    try std.testing.expectEqual(itf.NoteMapEntry{ .note = 59, .sample = 2 }, ins.note_map[71]);
    try std.testing.expectEqual(itf.NoteMapEntry{ .note = 72, .sample = 1 }, ins.note_map[72]);

    const ve = &ins.vol_env;
    try std.testing.expect(ve.on and ve.sustain and ve.carry and !ve.loop and !ve.filter);
    try std.testing.expectEqual(@as(u8, 4), ve.nodes);
    try std.testing.expectEqual(@as(u8, 1), ve.sus_begin);
    try std.testing.expectEqual(@as(u8, 2), ve.sus_end);
    try std.testing.expectEqualSlices(itf.Envelope.Node, &[_]itf.Envelope.Node{
        .{ .value = 0, .tick = 0 },
        .{ .value = 64, .tick = 10 },
        .{ .value = 48, .tick = 20 },
        .{ .value = 32, .tick = 120 },
    }, ve.points[0..4]);

    const pe = &ins.pan_env;
    try std.testing.expect(pe.on and pe.loop and !pe.sustain and !pe.carry);
    try std.testing.expectEqual(@as(u8, 3), pe.nodes);
    try std.testing.expectEqual(@as(u8, 0), pe.loop_begin);
    try std.testing.expectEqual(@as(u8, 2), pe.loop_end);
    try std.testing.expectEqualSlices(itf.Envelope.Node, &[_]itf.Envelope.Node{
        .{ .value = -32, .tick = 0 },
        .{ .value = 32, .tick = 64 },
        .{ .value = -32, .tick = 128 },
    }, pe.points[0..3]);

    const te = &ins.pitch_env;
    try std.testing.expect(te.on and te.filter and !te.loop and !te.sustain);
    try std.testing.expectEqual(@as(u8, 2), te.nodes);
    try std.testing.expectEqualSlices(itf.Envelope.Node, &[_]itf.Envelope.Node{
        .{ .value = 31, .tick = 0 },
        .{ .value = -15, .tick = 99 },
    }, te.points[0..2]);
}

test "sanitizeEnvelope drops flags whose indices name no node (the 1.x guard)" {
    var env = itf.Envelope{
        .on = true,
        .loop = true,
        .sustain = true,
        .nodes = 3,
        .loop_begin = 0,
        .loop_end = 200, // names no node -> the flag must go
        .sus_begin = 2,
        .sus_end = 1, // begin past end -> the flag must go
    };
    env.points[0].tick = 7; // must be pinned back to 0
    loader.sanitizeEnvelope(&env);
    try std.testing.expect(env.on and !env.loop and !env.sustain);
    try std.testing.expectEqual(@as(u16, 0), env.points[0].tick);
    try std.testing.expectEqual(@as(u8, 200), env.loop_end); // value kept: byte identity

    var ok = itf.Envelope{
        .on = true,
        .loop = true,
        .sustain = true,
        .nodes = 3,
        .loop_begin = 0,
        .loop_end = 2,
        .sus_begin = 1,
        .sus_end = 1,
    };
    loader.sanitizeEnvelope(&ok);
    try std.testing.expect(ok.loop and ok.sustain); // valid flags survive
}

test "a module's counts match openmpt123 --info" {
    const gpa = std.testing.allocator;
    const Info = struct { path: []const u8, patterns: usize, instruments: usize, samples: usize };
    for ([_]Info{
        .{ .path = "tests/corpus/inst/tick-residue.it", .patterns = 4, .instruments = 3, .samples = 3 },
        // ... and one Impulse Tracker itself wrote (2.15)
        .{ .path = "gallery/it/djfl_-_unafraid.it", .patterns = 31, .instruments = 9, .samples = 13 },
    }) |info| {
        errdefer std.debug.print("{s}\n", .{info.path});
        const bytes = try std.fs.cwd().readFileAlloc(gpa, info.path, 16 << 20);
        defer gpa.free(bytes);
        const mod = try loader.load(gpa, bytes);
        defer mod.deinit();
        try std.testing.expectEqual(info.patterns, mod.patternCount());
        try std.testing.expectEqual(info.instruments, mod.instrumentCount());
        try std.testing.expectEqual(info.samples, mod.sampleCount());
        try std.testing.expect(mod.flags.instruments);
        // every sample must carry PCM data (the used ones — M27 fills the
        // rest of the address space with blanks)
        for (mod.samples[0..mod.sampleCount()]) |s| try std.testing.expect(s.data.len > 0);
    }
}

test "C5a: the loader keeps the file's PatNum, and order-oor.it is its shape" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/order-oor.it", 1 << 20);
    defer gpa.free(bytes);
    const mod = try loader.load(gpa, bytes);
    defer mod.deinit();

    // FOUR patterns declared, and the fourth is DECLARED AND EMPTY —
    // which is the whole reason the count has to be kept: the slot law
    // gives every song all 256 slots, so after the load nothing else
    // in the module can say how many the FILE had.
    try std.testing.expectEqual(@as(usize, 4), mod.declared_patterns);
    try std.testing.expectEqual(@as(usize, 4), mod.patternSpan());
    try std.testing.expect(mod.patterns[3].isBlank()); // ... and empty
    try std.testing.expectEqual(@as(usize, 3), mod.patternCount()); // too small
    try std.testing.expectEqual(@as(u16, 64), mod.patterns[3].rows); // 7.68 s of it

    // the order list is the file's own bytes, untouched: 5 and 200 are
    // both outside the span and the transport skips them — the LOADER
    // does not rewrite them, because the order editor draws what the
    // file says and a pattern typed into slot 5 must start playing
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0, 5, 1, 3, 200, 2, 0xFF },
        mod.orders,
    );
}

/// A module that carries its own macro table (Flags bit 7 + Special bit 3,
/// behind an edit history): SF0 = host channel, SF1 = the last Oxx, and
/// three fixed macros that are one MIDI status byte each.
fn expectMidiConfig(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const t = std.testing;
    const mod = try loader.load(gpa, bytes);
    defer mod.deinit();
    try t.expectEqual(itf.MIDI_CFG_LEN, mod.midi_cfg.?.len);
    try t.expectEqualStrings("F0F000h", mod.midiMacro(.sfx, 0));
    try t.expectEqualStrings("F0F000o", mod.midiMacro(.sfx, 1));
    try t.expectEqualStrings("", mod.midiMacro(.sfx, 2));
    try t.expectEqualStrings("F0F00178", mod.midiMacro(.zxx, 0x0F));
    try t.expectEqualStrings("FA", mod.midiMacro(.zxx, 0x7A));
    try t.expectEqualStrings("FF", mod.midiMacro(.zxx, 0x7F));

    // ... and the writer puts it back: both bits, the same 4896 bytes
    const out = try writer.write(gpa, mod);
    defer gpa.free(out);
    try t.expect(std.mem.readInt(u16, out[0x2C..0x2E], .little) & 128 != 0);
    try t.expect(std.mem.readInt(u16, out[0x2E..0x30], .little) & 8 != 0);
    const back = try loader.load(gpa, out);
    defer back.deinit();
    try t.expectEqualSlices(u8, mod.midi_cfg.?, back.midi_cfg.?);

    // bit 7 alone is enough (macro-lastnote.it sets both; this one
    // clears Special bit 3 and keeps the block where it was)
    const one = try gpa.dupe(u8, bytes);
    defer gpa.free(one);
    std.mem.writeInt(u16, one[0x2E..0x30], std.mem.readInt(u16, one[0x2E..0x30], .little) & ~@as(u16, 8), .little);
    const m1 = try loader.load(gpa, one);
    defer m1.deinit();
    try t.expectEqualStrings("F0F000o", m1.midiMacro(.sfx, 1));

}

test "s164: the embedded MIDI configuration is read on either header bit and written back whole" {
    const gpa = std.testing.allocator;
    const t = std.testing;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/midi-macros.it", 1 << 20);
    defer gpa.free(bytes);
    try expectMidiConfig(gpa, bytes);

    // a file with none plays IT's own ITMIDI.CFG: SF0 = cutoff, Z80..Z8F
    // = resonance 00..78 in eights, nothing else
    const plain = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/flt-zxx.it", 1 << 20);
    defer gpa.free(plain);
    const pm = try loader.load(gpa, plain);
    defer pm.deinit();
    try t.expect(pm.midi_cfg == null);
    try t.expectEqualStrings("F0F000z", pm.midiMacro(.sfx, 0));
    try t.expectEqualStrings("", pm.midiMacro(.sfx, 1));
    try t.expectEqualStrings("F0F00100", pm.midiMacro(.zxx, 0x00));
    try t.expectEqualStrings("F0F00178", pm.midiMacro(.zxx, 0x0F));
    try t.expectEqualStrings("", pm.midiMacro(.zxx, 0x10));
    const pout = try writer.write(gpa, pm);
    defer gpa.free(pout);
    try t.expectEqual(@as(u16, 0), std.mem.readInt(u16, pout[0x2C..0x2E], .little) & 128);
}

test "s164: ... and out of OpenMPT's ZxxSecrets.it (skips without local/_corpus/openmpt-tests)" {
    const gpa = std.testing.allocator;
    const bytes = try foreign.read(gpa, "openmpt-tests", "ZxxSecrets.it");
    defer gpa.free(bytes);
    try expectMidiConfig(gpa, bytes);
}

test "non-IT data is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotAnItFile, loader.load(gpa, "MThd not a module"));
    try std.testing.expectError(error.UnexpectedEof, loader.load(gpa, "IM"));
}


// s55, m64's report: *"on the samples page, when I click import and the
// samples list is still empty ... the import is refused. I get IMPORT
// REFUSED: 99 samples is IT's own P## ceiling."* The caller asked
// `m.samples.len >= 99`, and since VIII.3 that length IS the address
// space — 255 in every session — so a SAMPLE IMPORT was refused on every
// song for four sessions. **The room a table has left is a question only
// `firstBlank*` can answer**; a length cannot, because under the law it
// stopped counting content. This pins the two apart in the shape of his
// gesture: the bare boot's own template, nothing loaded.
test "an empty song has room to import into (the .len triage, 7th)" {
    const gpa = std.testing.allocator;
    const mod = try itf.Module.createEmpty(gpa, "untitled");
    defer mod.deinit();

    // the ADDRESS SPACE is full-size from the first frame ...
    try std.testing.expectEqual(itf.SAMPLES_MAX, mod.samples.len);
    try std.testing.expectEqual(itf.INSTRUMENTS_MAX, mod.instruments.len);
    // ... while the CONTENT is nothing, which is the number every
    // "is there room?" has to read
    try std.testing.expectEqual(@as(usize, 0), mod.sampleCount());
    try std.testing.expectEqual(@as(?usize, 0), mod.firstBlankSample());
    try std.testing.expectEqual(@as(?usize, 0), mod.firstBlankInstrument());
    // the old predicate, kept here as the counter-example: it says FULL
    // on a song with nothing in it
    try std.testing.expect(mod.samples.len >= 99);

    // and it stays answerable with content in the middle: an import
    // lands in the first HOLE, not past the last used slot
    const pcm = [_]i16{ 1, 2, 3, 4 };
    _ = try mod.appendSampleAt(0, "a", "a.wav", 8363, 1, &pcm);
    _ = try mod.appendSampleAt(2, "c", "c.wav", 8363, 1, &pcm);
    try std.testing.expectEqual(@as(?usize, 1), mod.firstBlankSample());
    try std.testing.expectEqual(@as(usize, 3), mod.sampleCount());
}
