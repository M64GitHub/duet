//! THE LIBRARY'S TEST ROOT (XXI.c) — reached from src/duet.zig's own
//! `test` block, so the module tests itself: the engine files' tests
//! (`_ = @import`, the standing idiom), the pitch math, the M7 hybrid
//! scheduling tests, the 2SID export oracle, the drift pins between
//! deliberately duplicated constants. The app's reducers test from
//! src/app/tests.zig — a file belongs to ONE module.

test {
    _ = @import("player/player.zig");
}
test {
    _ = @import("project.zig");
}
test {
    _ = @import("it/format.zig"); // the orderlist's fixed-capacity buffer
}
test {
    _ = @import("audio/tap.zig"); // the master-mix ring
}
test {
    _ = @import("audio/dsp.zig"); // THE ROOM (M17) — faders, the master chain
}
test {
    _ = @import("audio/wav.zig"); // the sample-import reader + the stream writer
}
test {
    _ = @import("song.zig"); // THE SONG IS ONE (XXI.b) — the document, the pool, the resolver
    _ = @import("graph.zig"); // THE GRAPH IS ONE (XXI.a) — the Engine, the one assembly
    _ = @import("bounce.zig"); // THE BOUNCE (M18) — the stepping render job over it
    _ = @import("events.zig"); // THE EVENT RING (XXI.d) — the SPSC ring, the markers' type
}

test {
    _ = @import("sid/swexport.zig"); // EXPORT SID -> .SWM (crosses it/sid; the SD dialect is sid/sdfx.zig)
    _ = @import("sid/swiwriter.zig"); // .swi save (the editor's round trips sit beside the editor since XXI.c)
    _ = @import("sid/rig.zig"); // THE RIG — chips, the fixed home, columns
    _ = @import("sid/dust.zig"); // DUST (XIII) — the synth's pure core
    _ = @import("sid/dusk.zig"); // DUSK (XIV) — the wavetable synth's pure core
    _ = @import("sid/duskrack.zig"); // ... and its frame-memory side (pure too)
    _ = @import("sid/fm.zig"); // DUST FM (XXX) — the audio-rate layer's pure core
    _ = @import("sid/fmlab.zig"); // ... and THE LAB through a real reSID: depth 0 IS the plain voice
}

// dust.zig restates the PAL clock rather than importing engine.zig (it
// stays cImport-free so `zig build test` never links reSID). If the two
// ever drift, every DUST note is in the wrong key.
// fm.zig restates it too, for the same reason.
test "DUST FM's clock is the engine's clock" {
    const fm = @import("sid/fm.zig");
    const eng = @import("sid/engine.zig");
    try @import("std").testing.expectEqual(eng.PAL_CLOCK, fm.PAL_CLOCK);
}

test "DUST's clock is the engine's clock" {
    const dust = @import("sid/dust.zig");
    const eng = @import("sid/engine.zig");
    try @import("std").testing.expectEqual(eng.PAL_CLOCK, dust.PAL_CLOCK);
}

// rig.zig restates the 64 rather than importing the IT format (it stays
// dependency-free so the reducer is unit-testable on its own). If the two
// ever drift, the SD block's fixed home walks off the end of the module.
test "rig's channel space is the IT module's channel space" {
    const rig = @import("sid/rig.zig");
    const itf = @import("it/format.zig");
    try @import("std").testing.expectEqual(itf.MAX_CHANNELS, rig.MAX_CHANNELS);
}

// m64's bam1 catch: a 1.5 s decaying kick retriggered every 4 rows.
// The voice never stops, so an amp-only VU sat at 255 forever — the
// meter pinned at maximum and the note flashes (upward level jumps)
// died after the first hit. The VU must follow the SOUND, and every
// retrigger must be visible to the UI even when the level does not dip.
test "VU follows the sound of a retriggered long sample; triggers count" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();

    const N = 66150; // 1.5 s at 44100
    const data = try gpa.alloc(i16, N);
    defer gpa.free(data);
    for (data, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(N));
        const env = @exp(-6.0 * t); // a kick's decay
        const ph = @as(f32, @floatFromInt(i)) * 0.02;
        s.* = @intFromFloat(env * 30000.0 * @sin(ph));
    }
    _ = try m.appendSample("kick", "kick.wav", 44100, 1, data);
    var r: usize = 0; // C-5 01 every 4 rows = every 480 ms at 6/125
    while (r < 32) : (r += 4) m.patterns[0].cells[r * itf.MAX_CHANNELS] = .{ .note = 61, .ins = 1 };

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.playing.store(true, .release);

    var out: [1920]f32 = undefined; // 20 ms stereo
    var vu_min: u8 = 255;
    var vu_max: u8 = 0;
    var trigs: usize = 0;
    var last_trig = p.note_trig[0].load(.monotonic);
    var chunk: usize = 0;
    while (chunk < 50) : (chunk += 1) { // ~1 s = notes at rows 0, 4, 8
        @memset(&out, 0);
        p.render(out[0..]);
        const t = p.note_trig[0].load(.monotonic);
        if (t != last_trig) {
            trigs += 1;
            last_trig = t;
        }
        if (chunk == 0) continue; // the first tick has no measured span yet
        const v = p.vu_levels[0].load(.monotonic);
        vu_min = @min(vu_min, v);
        vu_max = @max(vu_max, v);
    }
    try std.testing.expect(vu_max > 200); // each hit reads loud
    try std.testing.expect(vu_min < 120); // and decays before the next
    try std.testing.expectEqual(@as(usize, 3), trigs); // rows 0, 4, 8
}

// s117 — THE FLASH COUNTS NOTES, NOT GATES, on the IT side too: a Gxx
// row with a note glides there without retriggering (s14's rule kept
// it off the counter), but a note stands in the column and m64 asked
// for the note's view — the same law the SW L= tie and porta rows
// got. A Gxx row WITHOUT a note (a bare slide) still does not count.
test "note_trig: a Gxx glide row with a note counts, a bare Gxx does not" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "glide");
    defer m.deinit();
    m.speed = 6;
    m.tempo = 125;
    var data: [48000]i16 = undefined; // a second of tone, loud and steady
    for (&data, 0..) |*s, i| s.* = @intFromFloat(20000.0 * @sin(@as(f32, @floatFromInt(i)) * 0.05));
    _ = try m.appendSample("tone", "tone.wav", 44100, 1, data[0..]);
    const g: u8 = 'G' - 'A' + 1; // the cell's fx byte: 1..26 = A..Z
    m.patterns[0].cells[0 * itf.MAX_CHANNELS] = .{ .note = 61, .ins = 1 }; // C-5: a start
    m.patterns[0].cells[4 * itf.MAX_CHANNELS] = .{ .note = 68, .fx = g, .fxparam = 0x20 }; // G-5 G20: a glide, a NOTE
    m.patterns[0].cells[8 * itf.MAX_CHANNELS] = .{ .fx = g, .fxparam = 0x20 }; // bare G20: no note

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.playing.store(true, .release);
    var out: [1920]f32 = undefined;
    var trigs: usize = 0;
    var last = p.note_trig[0].load(.monotonic);
    var chunk: usize = 0;
    while (chunk < 60) : (chunk += 1) { // 1.2 s: rows 0..9 at 6/125
        @memset(&out, 0);
        p.render(out[0..]);
        const t = p.note_trig[0].load(.monotonic);
        if (t != last) {
            trigs += 1;
            last = t;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), trigs); // row 0 and the glide at row 4
}

// The file dialog's AUDITION (SPACE): PCM that lives in no module at
// all must sound, and the slot must come back when the preview is cut —
// that handshake is what makes the UI-owned buffer safe to free.
test "audition: the preview sample slot plays, then hands the slot back" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createEmpty(gpa, "t"); // no samples whatsoever
    defer m.deinit();
    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);

    var sq: [4000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    p.preview_smp[0] = .{
        .flags = .{ .has_data = true, .bits16 = true },
        .length = sq.len,
        .c5speed = 8363,
        .channels = 1,
        .data = &sq,
    };
    p.jamPush(true, 61, pl.JAM_RAW_SAMPLE | pl.JAM_PREVIEW_BASE); // C-5

    var out: [9600]f32 = @splat(0); // ~100 ms stereo, transport STOPPED
    p.render(out[0..]);
    var peak: f32 = 0;
    for (out) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.05);
    try std.testing.expectEqual(@as(u8, 1), p.previewBusy()); // slot 0 held

    // the next audition cuts this one: a brisk fade, then the slot is
    // free for the UI to refill (and free the old PCM)
    p.jamPush(false, pl.JAM_CUT_PREVIEW, 0);
    var i: usize = 0;
    while (i < 40 and p.previewBusy() != 0) : (i += 1) {
        @memset(&out, 0);
        p.render(out[0..]);
    }
    try std.testing.expectEqual(@as(u8, 0), p.previewBusy());
    try std.testing.expect(i < 40); // it really did release
}

// THE TRANSPARENCY PIN (M17): byte identity is an order-of-additions
// fact, so the promise is structural — a VIRGIN room takes the literal
// pre-mixer code path. Three players, same song: no room at all, a
// virgin room wired, and an armed -6 dB IT-SUM fader. The first two
// must be BIT-identical; the third must be exactly ref[i] * gain,
// because the sum buffer accumulates in the same voice order over a
// zeroed span and the armed-from-off ramp snaps to its target.
test "M17 transparency: virgin room is bit-identical; the sum fader is exact" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const dsp = @import("audio/dsp.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[4 * itf.MAX_CHANNELS + 2] = .{ .note = 49, .ins = 1 };

    var room_virgin: dsp.Room = .{};
    var gen_virgin = std.atomic.Value(u32).init(1);
    var room_armed: dsp.Room = .{};
    room_armed.it_sum.fader = .{ .on = true, .db = -6.0 };
    var gen_armed = std.atomic.Value(u32).init(1);

    const players = try gpa.alloc(pl.Player, 3);
    defer gpa.free(players);
    for (players) |*p| p.init(m, 48000);
    players[1].wireRoom(&room_virgin, &gen_virgin);
    players[2].wireRoom(&room_armed, &gen_armed);

    const g = dsp.dbToLin(-6.0);
    var bufs: [3][9600]f32 = undefined;
    var chunk: usize = 0;
    while (chunk < 5) : (chunk += 1) {
        for (players, 0..) |*p, pi| {
            if (chunk == 0) p.playing.store(true, .release);
            @memset(&bufs[pi], 0);
            p.render(bufs[pi][0..]);
        }
        try std.testing.expectEqualSlices(f32, &bufs[0], &bufs[1]);
        for (bufs[0], bufs[2]) |ref, got| {
            try std.testing.expectEqual(ref * g, got);
        }
    }
    // and the strip meter saw the sound (exact peak, swap-to-read)
    const peak: f32 = @bitCast(players[1].sum_peak_pub.swap(0, .monotonic));
    try std.testing.expect(peak > 0.05);
}

// THE I.3c PIN: the EQ obeys the same transparency bar as the faders.
// A DIALED but BYPASSED channel EQ is the literal old path — the .zon
// keeps the dialed numbers for A/B, and the render must not know. An
// ARMED one routes through the shared scratch and SHAPES the sound:
// the beep's ~104 Hz fundamental sits under the 120 Hz LOW shelf, so
// +12 dB there grows the RMS by a measurable factor.
test "I.3c transparency: bypassed-dialed EQ is bit-identical; armed EQ shapes" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const dsp = @import("audio/dsp.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[4 * itf.MAX_CHANNELS + 2] = .{ .note = 49, .ins = 1 };

    var room_dialed: dsp.Room = .{}; // dialed hard, still bypassed
    room_dialed.chan_eq[0] = .{ .on = false, .lo_db = 12.0, .hi_db = -12.0 };
    var gen_dialed = std.atomic.Value(u32).init(1);
    var room_armed: dsp.Room = .{};
    room_armed.chan_eq[0] = .{ .on = true, .lo_db = 12.0 };
    var gen_armed = std.atomic.Value(u32).init(1);

    const players = try gpa.alloc(pl.Player, 3);
    defer gpa.free(players);
    for (players) |*p| p.init(m, 48000);
    players[1].wireRoom(&room_dialed, &gen_dialed);
    players[2].wireRoom(&room_armed, &gen_armed);

    var bufs: [3][9600]f32 = undefined;
    var rms: [3]f64 = @splat(0);
    var armed_differs = false;
    var chunk: usize = 0;
    while (chunk < 5) : (chunk += 1) {
        for (players, 0..) |*p, pi| {
            if (chunk == 0) p.playing.store(true, .release);
            @memset(&bufs[pi], 0);
            p.render(bufs[pi][0..]);
            for (bufs[pi]) |s| rms[pi] += @as(f64, s) * s;
        }
        try std.testing.expectEqualSlices(f32, &bufs[0], &bufs[1]);
        if (!std.mem.eql(f32, &bufs[0], &bufs[2])) armed_differs = true;
    }
    try std.testing.expect(armed_differs);
    // the shelf grew the low fundamental: clearly louder, not noise
    try std.testing.expect(rms[2] > rms[0] * 1.5);
    // and the second channel (no EQ of its own) still sounded — the
    // per-channel walk mixes it direct, beside the scratch channel
    try std.testing.expect(rms[2] < rms[0] * 16.0);
}

// The M9 authoring loop, engine-level: a from-scratch module with an
// imported sample and one authored note must be audible.
test "createEmpty + appendSample + a note = audible PCM" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0] = .{ .note = 61, .ins = 1 }; // row 0 ch 1: C-5 P01
    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.playing.store(true, .release);
    var out: [9600]f32 = undefined; // ~100 ms stereo
    p.render(out[0..]);
    var peak: f32 = 0;
    for (out) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.05);
}

// ---- XIII.a — DUST, through the real thing --------------------------
//
// `dust.zig` is unit-tested on its own (it is pure); these two are the
// SEAM: the pure core driving a REAL reSID instance, and the player
// dispatching a SYN column's notes at the row's own tick boundary.
// Only this test root links the chip, which is why they live here.

test "DUST: an armed slot renders, an unarmed rack writes nothing at all" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();

    // BORN UNARMED: enabled, nothing armed, and the buffer is untouched
    rack.enabled.store(true, .release);
    var out: [4800]f32 = @splat(0);
    rack.render(out[0..], .{});
    for (out) |s| try std.testing.expectEqual(@as(f32, 0), s);

    // armed + a note: the default patch sounds, and it keeps sounding
    // across spans (the chip's envelope is state, not a one-shot)
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.slots[0].pushNoteOn(61, 1); // C-5 through D01
    var peak: f32 = 0;
    for (0..6) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        for (out) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak > 0.05);

    // ... and a note-off releases it: the tail decays toward silence
    rack.slots[0].pushNoteOff(61);
    var last: f32 = 0;
    for (0..40) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        last = 0;
        for (out) |s| last = @max(last, @abs(s));
    }
    try std.testing.expect(last < peak / 4);
}

// ---- XXX — DUST's FM, through the real thing ------------------------

fn dustFmRender(gpa: @import("std").mem.Allocator, bank: anytype, with_alloc: bool, out: []f32) !void {
    const std = @import("std");
    const dustrack = @import("sid/dustrack.zig");
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    if (with_alloc) rack.useAllocator(gpa);
    rack.enabled.store(true, .release);
    try rack.arm(0, bank, 0, .mos6581, .interpolate);
    rack.slots[0].pushNoteOn(49, 1); // C-4 through D01
    var k: usize = 0;
    while (k < out.len) : (k += 960) {
        const n = @min(@as(usize, 960), out.len - k);
        @memset(out[k .. k + n], 0);
        rack.render(out[k .. k + n], .{});
        if (k == 960 * 30) rack.slots[0].pushNoteOff(49);
    }
    _ = std;
}

test "XXX: a DUST patch with FM on and nothing connected sounds as the plain patch" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const gpa = std.testing.allocator;
    var plain: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var fmb = plain;
    fmb[0].fm.on = true;
    fmb[0].fm.amt = @splat(0); // SID LAST, every connection at 0: the SID alone
    try std.testing.expectEqual(dustm.ENGINE_DUST_V1, fmb[0].engine);
    const a = try gpa.alloc(f32, 960 * 80);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, 960 * 80);
    defer gpa.free(b);
    try dustFmRender(gpa, &plain, true, a);
    try dustFmRender(gpa, &fmb, true, b);
    // the per-sample road and the block road differ only by the DC
    // blocker's denormal guard (once a call vs once a sample)
    var worst: f32 = 0;
    var peak: f32 = 0;
    for (a, b) |x, y| {
        worst = @max(worst, @abs(x - y));
        peak = @max(peak, @abs(x));
    }
    try std.testing.expect(peak > 0.05);
    try std.testing.expect(worst < 1e-6);
    // a patch at engine 2 plays too (v1 AND v2 in this build)
    fmb[0].engine = dustm.ENGINE_DUST_V2;
    try dustFmRender(gpa, &fmb, true, b);
    for (a, b) |x, y| try std.testing.expect(@abs(x - y) < 1e-6);
}

test "XXX: DUST FM moves the sound on all three voices, stays finite, and needs the Engine's allocator" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const gpa = std.testing.allocator;
    var plain: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    plain[0].wave_base = @splat(0x10); // triangles: FM shows on them
    for (0..6) |algo| {
        var fmb = plain;
        fmb[0].fm.on = true;
        fmb[0].fm.setAlgo(@enumFromInt(algo));
        if (algo == 0) fmb[0].fm.amt[2] = 250; // past the floor: the lock in a chord
        fmb[0].fm.fb[0] = 0.5;
        const a = try gpa.alloc(f32, 960 * 50);
        defer gpa.free(a);
        const b = try gpa.alloc(f32, 960 * 50);
        defer gpa.free(b);
        try dustFmRender(gpa, &plain, true, a);
        try dustFmRender(gpa, &fmb, true, b);
        var diff: f64 = 0;
        for (a, b) |x, y| {
            try std.testing.expect(std.math.isFinite(y));
            diff += @abs(@as(f64, x) - y);
        }
        try std.testing.expect(diff > 1.0);
        // a rack with no allocator has no FM: the patch plays as plain DUST
        try dustFmRender(gpa, &fmb, false, b);
        for (a, b) |x, y| try std.testing.expectEqual(x, y);
    }
}

test "XXX.2c: a route into an FM link or ratio plays exactly what dialing it does" {
    // velocity is exactly 1.0 on a pushed note, so a route from it is a
    // constant offset — and the offset in the face's own units must give
    // the very bytes the dialed number gives: 100 % + 50 % into the SID is
    // 150 %, OP2's 1.000 + 500 thousandths is 1.500
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const gpa = std.testing.allocator;
    var plain: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    plain[0].wave_base = @splat(0x10);
    plain[0].fm.on = true; // SID LAST: op3>op2, op2>op1 1.50, op1>sid 100
    var dialed = plain;
    dialed[0].fm.amt[2] = 150;
    dialed[0].fm.ops[1].ratio = 1.5;
    var routed = plain;
    routed[0].routes[0] = .{ .src = .velocity, .dst = .fm_link_3, .amount = 50 };
    routed[0].routes[1] = .{ .src = .velocity, .dst = .fm_ratio_2, .amount = 500 };
    const a = try gpa.alloc(f32, 960 * 40);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, 960 * 40);
    defer gpa.free(b);
    try dustFmRender(gpa, &dialed, true, a);
    try dustFmRender(gpa, &routed, true, b);
    for (a, b) |x, y| try std.testing.expectEqual(x, y);
    // ... and it is a move: the plain section sounds otherwise
    try dustFmRender(gpa, &plain, true, b);
    var diff: f64 = 0;
    for (a, b) |x, y| diff += @abs(@as(f64, x) - y);
    try std.testing.expect(diff > 1.0);
}

test "XXX Phase 3: the SID IN targets move the sound through a real reSID, and stay finite" {
    // each target alone against the same FM patch with it unset (FM on,
    // nothing connected IS the plain patch — pinned above), on the voice
    // shape that can hear it: PW on a pulse, CUT through the filter, SYNC
    // on a saw whose carrier is not the master's ratio
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const gpa = std.testing.allocator;
    const Case = enum { pw, cut, sync };
    for ([_]Case{ .pw, .cut, .sync }) |case| {
        var plain: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
        plain[0].fm.on = true;
        plain[0].fm.amt = @splat(0);
        switch (case) {
            .pw => plain[0].wave_base = @splat(0x40),
            .cut => {
                plain[0].filter_base.route = 7;
                plain[0].filter_base.lp = true;
                plain[0].filter_base.cutoff = 600;
            },
            .sync => plain[0].fm.carrier = 2.37,
        }
        var moved = plain;
        moved[0].fm.ops[1].ratio = 0.5;
        switch (case) {
            .pw => {
                moved[0].fm.pw_src = .op2;
                moved[0].fm.pw_amt = 1500;
            },
            .cut => {
                moved[0].fm.cut_src = .op2;
                moved[0].fm.cut_amt = 500;
            },
            .sync => moved[0].fm.sync_src = .op2,
        }
        const a = try gpa.alloc(f32, 960 * 40);
        defer gpa.free(a);
        const b = try gpa.alloc(f32, 960 * 40);
        defer gpa.free(b);
        try dustFmRender(gpa, &plain, true, a);
        try dustFmRender(gpa, &moved, true, b);
        var diff: f64 = 0;
        for (a, b) |x, y| {
            try std.testing.expect(std.math.isFinite(y));
            diff += @abs(@as(f64, x) - y);
        }
        try std.testing.expect(diff > 1.0);
        // ... and an op that only the target names is the one thing that
        // changed: the same patch with the target's AMOUNT at 0 (or no
        // sync) renders the plain bytes
        var off = moved;
        off[0].fm.pw_amt = 0;
        off[0].fm.cut_amt = 0;
        off[0].fm.sync_src = .none;
        try dustFmRender(gpa, &off, true, b);
        for (a, b) |x, y| try std.testing.expectEqual(x, y);
    }
}

test "XXX Phase 3+: a route into the CARRIER or the SID IN depth plays exactly what dialing it does" {
    // velocity is exactly 1.0 on a pushed note: +150 hundredths on a
    // CARRIER of 1.00 IS 2.50, +1500 steps on a PW depth of 0 IS 1500 —
    // the very samples, so the carrier reaches the voice at the note's start
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const gpa = std.testing.allocator;
    var plain: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    plain[0].wave_base = @splat(0x40);
    plain[0].fm.on = true;
    plain[0].fm.amt = @splat(0);
    plain[0].fm.ops[0].ratio = 0.5;
    plain[0].fm.pw_src = .op1;
    plain[0].fm.sync_src = .op1;
    var dialed = plain;
    dialed[0].fm.carrier = 2.5;
    dialed[0].fm.pw_amt = 1500;
    var routed = plain;
    routed[0].routes[0] = .{ .src = .velocity, .dst = .fm_carrier, .amount = 150 };
    routed[0].routes[1] = .{ .src = .velocity, .dst = .fm_pw_amt, .amount = 1500 };
    const a = try gpa.alloc(f32, 960 * 40);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, 960 * 40);
    defer gpa.free(b);
    try dustFmRender(gpa, &dialed, true, a);
    try dustFmRender(gpa, &routed, true, b);
    for (a, b) |x, y| try std.testing.expectEqual(x, y);
    try dustFmRender(gpa, &plain, true, b);
    var diff: f64 = 0;
    for (a, b) |x, y| diff += @abs(@as(f64, x) - y);
    try std.testing.expect(diff > 1.0);
}

// ---- XXXV.1 — EVERY DUST NOTE SOUNDS, through the real thing --------

/// Notes `DustRun.LEN` frames apart into a rack of its own, and what each one
/// sounds like alone. No note-off unless a case asks: a melody leans on the
/// next note to end the last one.
const DustRun = struct {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const Bank = [dustm.PATCHES]dustm.Patch;
    const LEN = 4800; // 100 ms
    const CALL = 480;

    /// What happens 10 ms before the next note, where a pattern's peek and
    /// its note-offs land.
    const Before = enum { nothing, peek, off, cut };

    rack: *dustrack.DustRack,

    fn init(bank: *const Bank) !DustRun {
        const rack = try std.testing.allocator.create(dustrack.DustRack);
        rack.init(48000);
        rack.useAllocator(std.testing.allocator);
        rack.enabled.store(true, .release);
        try rack.arm(0, bank, 0, .mos8580, .interpolate);
        return .{ .rack = rack };
    }

    fn deinit(self: *DustRun) void {
        self.rack.deinit();
        std.testing.allocator.destroy(self.rack);
    }

    fn render(self: *DustRun, out: []f32) void {
        @memset(out, 0);
        var at: usize = 0;
        while (at < out.len) : (at += CALL * 2)
            self.rack.render(out[at..@min(at + CALL * 2, out.len)], .{});
    }

    /// One note's length from here on, and its level in dB over the last half
    /// of it (a strum of 20 ms a voice is through by then).
    fn level(self: *DustRun, before: Before) f64 {
        var buf: [LEN * 2]f32 = undefined;
        const head = buf[0 .. (LEN - CALL) * 2];
        self.render(head);
        const slot = &self.rack.slots[0];
        switch (before) {
            .nothing => {},
            .peek => slot.armRestart(CALL),
            .off => slot.noteOff(),
            .cut => slot.cut(),
        }
        self.render(buf[head.len..]);
        return db(buf[LEN..head.len]);
    }

    fn db(x: []const f32) f64 {
        var e: f64 = 0;
        for (x) |v| e += @as(f64, v) * v;
        return 10 * @log10(e / @as(f64, @floatFromInt(x.len)) + 1e-12);
    }

    /// Every note of `ins` (patch addresses) within 6 dB of the first one of
    /// its patch, each voice of the chip alone.
    fn allSound(bank: *const Bank, ins: []const u8, before: Before) !void {
        for (0..3) |v| {
            var one = bank.*;
            for (one[0..4]) |*p| {
                p.voice_enable = @splat(false);
                p.voice_enable[v] = true;
            }
            var run = try init(&one);
            defer run.deinit();
            var first: [5]?f64 = @splat(null);
            for (ins, 0..) |i, k| {
                run.rack.slots[0].pushNoteOn(49, i);
                const l = run.level(before);
                const want = first[i] orelse l;
                first[i] = want;
                if (want < -40 or l < want - 6) {
                    std.debug.print("voice {d}, note {d} (D0{d}): {d:.1} dB, the first {d:.1}\n", .{ v + 1, k + 1, i, l, want });
                    return error.SilentNote;
                }
            }
        }
    }
};

test "XXXV.1: full sustain - every note sounds, whatever RESTART, release and strum say" {
    var bank: DustRun.Bank = @splat(DustRun.dustm.defaultPatch());
    const p = &bank[0];
    const four = [_]u8{ 1, 1, 1, 1 };
    // the counter stands at $FF, and nothing between the notes moves it
    p.adsr = @splat(0x00F0);
    try DustRun.allSound(&bank, &four, .nothing);
    p.strum_ms = 20;
    try DustRun.allSound(&bank, &four, .nothing);
    // release F takes 32 ms for its first step: a gate that is down for the
    // window, for a strum or since a note-off is still at $FF
    p.adsr = @splat(0x00FF);
    p.strum_ms = 5;
    try DustRun.allSound(&bank, &four, .nothing);
    p.strum_ms = 0;
    for ([_]DustRun.Before{ .off, .cut }) |b| try DustRun.allSound(&bank, &four, b);
    p.hard_restart = .soft;
    for ([_]DustRun.Before{ .nothing, .peek }) |b| try DustRun.allSound(&bank, &four, b); // a jam's front, a pattern's peek
    p.hard_restart = .full;
    for ([_]DustRun.Before{ .nothing, .peek }) |b| try DustRun.allSound(&bank, &four, b);
    // a wave table that opens the gate on its second step: that rise is the
    // note's own
    p.hard_restart = .off;
    p.wave_clock = .{ .len = 2, .loop_start = 1, .loop_end = 1, .rate = 200 };
    p.wave[0] = .{ .hold = false, .ctrl = 0x20 };
    p.wave[1] = .{ .hold = false, .ctrl = 0x21 };
    try DustRun.allSound(&bank, &four, .nothing);
}

test "XXXV.1: whichever patch played before - ENV A, a chip patch, a grain cloud" {
    var bank: DustRun.Bank = @splat(DustRun.dustm.defaultPatch()); // D02: sustain C
    bank[0].amp_src = .env_a;
    bank[2].gate_source = .grain; // D03: a cloud under an envelope, its window
    bank[2].grain_adsr = 0x0000; // falls to 0 between two grains
    bank[2].amp_src = .env_a;
    bank[2].grain_hz = 60;
    bank[3].adsr = @splat(0x00F0); // D04: a chip patch at full
    try DustRun.allSound(&bank, &.{ 1, 2, 1, 2, 2, 1, 1 }, .nothing);
    try DustRun.allSound(&bank, &.{ 2, 1, 4, 1, 4, 4, 2 }, .nothing);
    // the cloud's own level is its grains': only the notes after it are asked
    var one = bank;
    for (&one) |*p| p.voice_enable = .{ true, false, false };
    var run = try DustRun.init(&one);
    defer run.deinit();
    const slot = &run.rack.slots[0];
    slot.pushNoteOn(49, 1);
    const alone = run.level(.nothing);
    for ([_]u8{ 1, 2 }) |after| {
        slot.pushNoteOn(49, 3);
        _ = run.level(.nothing);
        slot.pushNoteOn(49, after);
        try DustRun.std.testing.expect(run.level(.nothing) > alone - 6);
    }
}

test "XXXV.1: SRC put on an envelope under a held note does not kill it" {
    const std = DustRun.std;
    // by the face (the bank is live) and by a cell that only names a patch,
    // with an envelope that moves and with a virgin one
    for ([_]bool{ true, false }) |by_face| for ([_]u16{ 20, 0 }) |attack| {
        var bank: DustRun.Bank = @splat(DustRun.dustm.defaultPatch());
        for (bank[0..2]) |*p| {
            p.voice_enable = .{ true, false, false };
            p.mod_envs[0] = .{ .attack_ms = attack, .release_ms = 400 };
        }
        bank[1].amp_src = .env_a;
        var run = try DustRun.init(&bank);
        defer run.deinit();
        const slot = &run.rack.slots[0];
        slot.pushNoteOn(49, 1);
        const held = run.level(.nothing);
        if (by_face) bank[0].amp_src = .env_a else slot.row(.{ .ins = 2 });
        try std.testing.expect(run.level(.nothing) > held - 1);
        try std.testing.expect(run.level(.off) > held - 1);
        try std.testing.expect(run.level(.nothing) > held - 12); // ... and it still fades
        // back on CHIP the gate stays: the envelope falls to its sustain
        slot.pushNoteOn(49, 0);
        _ = run.level(.nothing);
        if (by_face) bank[0].amp_src = .chip else slot.row(.{ .ins = 1 });
        try std.testing.expect(run.level(.nothing) > held - 1);
    };
}

test "XXXV.1: the chip's guard is only for an attack that starts at full" {
    // two chips, the same writes. One is asked after every single one of them,
    // on every voice, through attack, decay, sustain and release, with the
    // filter, noise, ring, sync and the test bit on: not one sample moves
    const std = DustRun.std;
    const eng = @import("sid/engine.zig");
    var a = try eng.Sid.init(.mos6581, .interpolate, 48000);
    defer a.deinit();
    var b = try eng.Sid.init(.mos6581, .interpolate, 48000);
    defer b.deinit();
    var rnd = std.Random.DefaultPrng.init(35);
    const r = rnd.random();
    var x: [16]i16 = undefined;
    var y: [16]i16 = undefined;
    var stood: [3]u8 = undefined;
    var gate: [3]bool = @splat(false);
    var wraps: [3]bool = @splat(false);
    var asked: usize = 0;
    var wrapped: usize = 0;
    for (0..6000) |k| {
        const reg: u8 = if (k < 25) @intCast(k) else r.uintLessThan(u8, 25);
        const val = r.int(u8);
        a.env(&stood);
        a.write(reg, val);
        b.write(reg, val);
        // the one state it is for is left alone: a gate raised over a counter
        // at $FF, until that attack takes its first step
        if (reg < 21 and reg % 7 == 4) {
            const v = reg / 7;
            wraps[v] = val & 1 == 1 and stood[v] == 0xFF and (wraps[v] or !gate[v]);
            gate[v] = val & 1 == 1;
            if (wraps[v]) wrapped += 1;
        }
        for (0..3) |v| {
            wraps[v] = wraps[v] and stood[v] == 0xFF;
            if (wraps[v]) continue;
            b.full(@intCast(v));
            asked += 1;
        }
        a.render(&x);
        b.render(&y);
        try std.testing.expectEqualSlices(i16, &x, &y);
    }
    try std.testing.expect(asked > 15000 and wrapped > 0);
}

/// THE MANUAL'S BELL: two operators that decay to nothing, the SID beside
/// them unheard, so a note's level says when it was struck.
fn dustBell() DustRun.dustm.Patch {
    var p = DustRun.dustm.defaultPatch();
    p.fm.on = true;
    p.fm.setAlgo(.digital);
    p.fm.amt = .{ 2.5, 0, 0, 0 };
    p.fm.out = .{ 1, 0, 0, 0, 0 };
    p.fm.ops[0].env = .{ 0, 120, 0, 300 };
    p.fm.ops[1] = .{ .ratio = 3.5, .env = .{ 0, 90, 0, 300 } };
    return p;
}

test "XXXV.1: RETRIG - GATE strikes the operators once, NOTE on every note" {
    const std = DustRun.std;
    const Case = enum { plain, env_a, strum, off };
    for ([_]Case{ .plain, .env_a, .strum, .off }) |case| for (0..3) |v| {
        var bank: DustRun.Bank = @splat(dustBell());
        const p = &bank[0];
        p.voice_enable = @splat(false);
        p.voice_enable[v] = true;
        switch (case) {
            .plain => {},
            .env_a => p.amp_src = .env_a,
            .strum => p.strum_ms = 10,
            .off => p.adsr = @splat(0x00F4),
        }
        const before: DustRun.Before = if (case == .off) .off else .nothing;
        var lv: [2][4]f64 = undefined;
        for ([_]DustRun.dustm.FmRetrig{ .gate, .note }, &lv) |rt, *row| {
            p.fm.retrig = rt;
            var run = try DustRun.init(&bank);
            defer run.deinit();
            for (row) |*l| {
                run.rack.slots[0].pushNoteOn(49, 1);
                l.* = run.level(before);
            }
        }
        // a voice whose gate falls between two notes (a note-off, or the strum
        // holding it back) strikes either way
        const falls = case == .off or (case == .strum and v > 0);
        for (1..4) |k| {
            try std.testing.expect(@abs(lv[1][k] - lv[1][0]) < 0.5);
            if (falls) try std.testing.expect(@abs(lv[0][k] - lv[0][0]) < 0.5);
        }
        if (!falls) try std.testing.expect(lv[0][1] < lv[0][0] - 12);
    };
}

test "XXXV.1: a glide does not strike under RETRIG NOTE, and one note is the same bytes either way" {
    const std = DustRun.std;
    var bank: DustRun.Bank = @splat(dustBell());
    const N = DustRun.LEN * 2;
    var one: [2][N]f32 = undefined;
    for ([_]DustRun.dustm.FmRetrig{ .gate, .note }, &one) |rt, *buf| {
        bank[0].fm.retrig = rt;
        var run = try DustRun.init(&bank);
        defer run.deinit();
        run.rack.slots[0].pushNoteOn(49, 1);
        run.render(buf);
    }
    try std.testing.expectEqualSlices(f32, &one[0], &one[1]);
    // bank[0] is on NOTE now: `Gxx` toward another note, then a real one
    var run = try DustRun.init(&bank);
    defer run.deinit();
    const slot = &run.rack.slots[0];
    slot.row(.{ .note = 49, .ins = 1 });
    const struck = run.level(.nothing);
    slot.row(.{ .note = 56, .fx = DustRun.dustm.FX_G, .param = 0x40 });
    try std.testing.expect(run.level(.nothing) < struck - 12);
    slot.row(.{ .note = 56 });
    try std.testing.expect(run.level(.nothing) > struck - 2);
}

// XV THE LIVE KNOBS — the three things a knob has to prove, through a
// REAL reSID: that it reaches the chip at all, that it reaches it while
// a note is sounding, and that what comes out is actually different.
//
// This is the answer to "how do we verify a live change, since --render
// takes no keys and ptydrive renders no audio": drive the rack directly
// and ASK THE CHIP (`curModel`/`curSampling` — the shim remembers what
// it was told, because reSID hands neither back).
test "XV: a DUST slot's chip model swaps LIVE, mid-note, and is audible" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const sidrig = @import("sid/rig.zig");
    const sidm = @import("sid/engine.zig"); // curModel speaks the ENGINE's enum
    const gpa = std.testing.allocator;

    // the filter ON, because that is where the two chips genuinely part
    // company: a bare sawtooth is the same accumulator on both, but the
    // 6581's and 8580's cutoff curves are nothing like each other
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].filter_base = .{ .cutoff = 400, .resonance = 8, .route = 7, .lp = true };

    // render the same note twice, once per chip, holding everything else
    var peaks: [2]f32 = @splat(0);
    var tail: [2][64]f32 = undefined;
    for ([_]sidrig.Model{ .mos6581, .mos8580 }, 0..) |m, i| {
        const rack = try gpa.create(dustrack.DustRack);
        defer gpa.destroy(rack);
        rack.init(48000);
        defer rack.deinit();
        rack.enabled.store(true, .release);
        try rack.arm(0, &bank, 0, m, .interpolate);
        try std.testing.expectEqual(@intFromEnum(m), @intFromEnum(rack.sids[0].?.curModel()));
        rack.slots[0].pushNoteOn(61, 1);
        var out: [4800]f32 = @splat(0);
        for (0..6) |_| {
            @memset(out[0..], 0);
            rack.render(out[0..], .{});
            for (out) |s| peaks[i] = @max(peaks[i], @abs(s));
        }
        @memcpy(&tail[i], out[0..64]);
    }
    try std.testing.expect(peaks[0] > 0.01 and peaks[1] > 0.01);
    // the two chips do not render the same thing
    var differs = false;
    for (tail[0], tail[1]) |a, b| {
        if (a != b) differs = true;
    }
    try std.testing.expect(differs);

    // ... and now the LIVE half: one rack, armed on 6581, sounding, and
    // the model published WHILE the note is held. Nothing is re-armed,
    // nothing is reset — the swap lands at the next span head.
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    rack.enabled.store(true, .release);
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.slots[0].pushNoteOn(61, 1);
    var out: [4800]f32 = @splat(0);
    for (0..3) |_| rack.render(out[0..], .{});
    try std.testing.expectEqual(sidm.Model.mos6581, rack.sids[0].?.curModel());

    rack.setModelAt(0, .mos8580); // the cockpit's ring, one stop
    // published, not applied: the chip only turns at a span head
    try std.testing.expectEqual(sidm.Model.mos6581, rack.sids[0].?.curModel());
    rack.render(out[0..], .{});
    try std.testing.expectEqual(sidm.Model.mos8580, rack.sids[0].?.curModel());

    // the note SURVIVED the swap — a live model change is not a retrigger
    var still: f32 = 0;
    for (0..3) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        for (out) |s| still = @max(still, @abs(s));
    }
    try std.testing.expect(still > 0.01);
}

// XV.1 — THE DEFECT THAT OPENED THE BLOCK: `stepQuality` re-sampled the
// SidEngine's chips and nothing else, so a rig-wide switch left DUST's
// four on the old method with nothing on screen to say so.
test "XV.1: the SAMPLING knob reaches DUST's own rack" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const sidm = @import("sid/engine.zig"); // curModel speaks the ENGINE's enum
    const gpa = std.testing.allocator;

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    rack.enabled.store(true, .release);
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    try rack.arm(2, &bank, 0, .mos8580, .interpolate);
    try std.testing.expectEqual(.interpolate, rack.sids[0].?.curSampling());

    // every armed slot moves, and the parked ones are simply not there
    try std.testing.expect(rack.setSamplingAll(.resample));
    try std.testing.expectEqual(.resample, rack.sids[0].?.curSampling());
    try std.testing.expectEqual(.resample, rack.sids[2].?.curSampling());
    try std.testing.expect(rack.sids[1] == null);

    // ... and the models did NOT come along for the ride: quality is
    // rig-wide, the chip is each slot's own (m64's ruling, s109)
    try std.testing.expectEqual(sidm.Model.mos6581, rack.sids[0].?.curModel());
    try std.testing.expectEqual(sidm.Model.mos8580, rack.sids[2].?.curModel());

    // a re-sampled chip still plays: registers, envelope and oscillator
    // all survive `set_sampling_parameters` — only the tables were rebuilt
    rack.slots[0].pushNoteOn(61, 1);
    var out: [4800]f32 = @splat(0);
    var peak: f32 = 0;
    for (0..6) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        for (out) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak > 0.01);
}

// XV — THE HUSH, the audio-thread half of the rack-silence handshake.
// While it is up the rack must contribute NOTHING and touch no chip;
// when it drops, the note that was playing is still there.
test "XV: the hush silences the rack without disturbing what it holds" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    rack.enabled.store(true, .release);
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.slots[0].pushNoteOn(61, 1);
    var out: [4800]f32 = @splat(0);
    var peak: f32 = 0;
    for (0..6) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        for (out) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak > 0.05);

    // hushed: the buffer comes back exactly as it went in (this rack
    // ADDS, so writing nothing IS its silence)
    rack.hush.store(true, .release);
    @memset(out[0..], 0);
    rack.render(out[0..], .{});
    for (out) |s| try std.testing.expectEqual(@as(f32, 0), s);

    // ... and letting go does not cost the note
    rack.hush.store(false, .release);
    var after: f32 = 0;
    for (0..3) |_| {
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
        for (out) |s| after = @max(after, @abs(s));
    }
    try std.testing.expect(after > 0.05);
}

// XV — the SidEngine's own half: the four chips publish and swap on the
// same law, so the cockpit's MODEL switch is heard without a device stop.
test "XV: a SID chip's model swaps at the span head, no device cycle" {
    const std = @import("std");
    const sidm = @import("sid/engine.zig");
    const gpa = std.testing.allocator;

    const eng = try gpa.create(sidm.SidEngine);
    defer gpa.destroy(eng);
    eng.* = .{ .sample_rate = 48000 };
    defer eng.deinit();
    try eng.setSid(0, .mos6581, .interpolate);
    eng.enabled.store(true, .release);
    // a fresh chip IS what it was built as — no first-render surprise
    try std.testing.expectEqual(sidm.Model.mos6581, eng.sids[0].?.curModel());

    eng.setModelAt(0, .mos8580);
    try std.testing.expectEqual(sidm.Model.mos6581, eng.sids[0].?.curModel());
    var out: [512]f32 = @splat(0);
    eng.render(out[0..], .{});
    try std.testing.expectEqual(sidm.Model.mos8580, eng.sids[0].?.curModel());

    // hushed, the engine touches nothing at all — including the want it
    // has not applied yet, which is still waiting when the hush drops
    eng.setModelAt(0, .mos6581);
    eng.hush.store(true, .release);
    eng.render(out[0..], .{});
    try std.testing.expectEqual(sidm.Model.mos8580, eng.sids[0].?.curModel());
    eng.hush.store(false, .release);
    eng.render(out[0..], .{});
    try std.testing.expectEqual(sidm.Model.mos6581, eng.sids[0].?.curModel());
}

// XIII.b+ — THE SYN STRIP, through the real thing. Three laws: a room
// nobody dialed is the XIII.a render SAMPLE FOR SAMPLE (born bypassed,
// the block's own bar), a dialed knob moves it, and a MUTE drops the
// arrival while the slot keeps running underneath.
test "DUST: the strip is transparent until it is dialed, then it is not" {
    const std = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const dsp = @import("audio/dsp.zig");
    const gpa = std.testing.allocator;

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var room: dsp.Room = .{};
    var gen = std.atomic.Value(u32).init(1);

    // the same slot, the same note, rendered twice: once with NO room
    // wired (XIII.a's loop) and once through a VIRGIN one
    var ref: [4800]f32 = undefined;
    var got: [4800]f32 = undefined;
    for ([_]bool{ false, true }) |wired| {
        const rack = try gpa.create(dustrack.DustRack);
        defer gpa.destroy(rack);
        rack.init(48000);
        defer rack.deinit();
        rack.enabled.store(true, .release);
        if (wired) rack.wireRoom(&room, &gen);
        try rack.arm(0, &bank, 0, .mos6581, .interpolate);
        rack.slots[0].pushNoteOn(61, 1);
        const out = if (wired) &got else &ref;
        @memset(out[0..], 0);
        rack.render(out[0..], .{});
    }
    try std.testing.expectEqualSlices(f32, ref[0..], got[0..]);

    // ... and now DIAL it: hard left places the whole strip on L, and
    // the meter says the fader is doing something
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    rack.enabled.store(true, .release);
    rack.wireRoom(&room, &gen);
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.slots[0].pushNoteOn(61, 1);
    room.dust_pan[0] = -100;
    room.dust[0].fader = .{ .on = true, .db = -6.0 };
    _ = gen.fetchAdd(1, .release);
    var l: f32 = 0;
    var r: f32 = 0;
    for (0..4) |_| {
        @memset(got[0..], 0);
        rack.render(got[0..], .{});
        var i: usize = 0;
        while (i < got.len) : (i += 2) {
            l = @max(l, @abs(got[i]));
            r = @max(r, @abs(got[i + 1]));
        }
    }
    try std.testing.expect(l > 0.02);
    try std.testing.expect(r < l / 20.0); // hard left really is left

    // THE MUTE drops the arrival, and the slot keeps running under it:
    // unmuting brings the SAME envelope back, not a note-on
    rack.mute.store(0b0001, .release);
    @memset(got[0..], 0);
    rack.render(got[0..], .{});
    for (got) |s| try std.testing.expectEqual(@as(f32, 0), s);
    try std.testing.expect(rack.peak_pub[0].load(.monotonic) != 0); // still metered
    rack.mute.store(0, .release);
    @memset(got[0..], 0);
    rack.render(got[0..], .{});
    var back: f32 = 0;
    for (got) |s| back = @max(back, @abs(s));
    try std.testing.expect(back > 0.02);
}

// m64, s82: "I place a note on the SYN channel at row 00 and press F6 —
// this note is not audible, it makes a click. Then it plays the note on
// 04. When the pattern LOOPS, the first note plays correctly. It appears
// the DUST synthesizer needs time to warm up."
//
// It did not. F6 restarts the transport, and `restart` asks every slot
// to silence itself — but the PLAYER dispatches row 0 in the SAME render
// call, and the rack drained that request at its span head, which is
// AFTER the note-on it was meant to precede. Gate up, then silence, a
// hair later: a click where a note should be, on the first row after a
// start and nowhere else. A pending reset is taken BEFORE the event of
// whichever road reaches it first now.
test "DUST: a restart does not eat the note on the row it restarts into" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const sidrig = @import("sid/rig.zig");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    const SYN1: usize = sidrig.DUST_BASE;
    m.patterns[0].cells[SYN1] = .{ .note = 61, .ins = 1 }; // row 0: C-5 D01

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.enabled.store(true, .release);

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.dust[0] = &rack.slots[0];
    p.dust_mask = @as(u64, 1) << @intCast(SYN1);
    p.dust_render_fn = dustrack.DustRack.renderFn;
    p.dust_render_ctx = rack;
    p.playing.store(true, .release);

    // F6's own road: the transport restarts, and row 0 lands in the very
    // next render call — the exact frame the bug lived in
    p.reset_request.store(true, .release);
    var out: [9600]f32 = undefined;
    var peak: f32 = 0;
    for (0..4) |_| {
        @memset(out[0..], 0);
        p.render(out[0..]);
        for (out) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak > 0.05); // it SOUNDS, and keeps sounding
    try std.testing.expect(rack.slots[0].gate); // ... because the gate is still up
}

// THE MOMENT XIII.a EXISTS FOR, as a test: a note typed on the SYN1
// column plays DUST — dispatched by the player at the row's tick
// boundary, rendered inside that same span — and NOTHING about it
// reaches the IT machine (no voice, no effect, no PCM).
test "DUST: a SYN column's note plays, and the IT side never sees it" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const sidrig = @import("sid/rig.zig");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    // a sample on channel 0 so "the IT side is silent" means something
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    const SYN1: usize = sidrig.DUST_BASE;
    m.patterns[0].cells[SYN1] = .{ .note = 61, .ins = 1 }; // row 0: C-5 D01

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.enabled.store(true, .release);

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.dust[0] = &rack.slots[0];
    p.dust_mask = @as(u64, 1) << @intCast(SYN1);
    p.dust_render_fn = dustrack.DustRack.renderFn;
    p.dust_render_ctx = rack;
    p.playing.store(true, .release);

    var out: [9600]f32 = undefined;
    var peak: f32 = 0;
    for (0..4) |_| {
        @memset(out[0..], 0);
        p.render(out[0..]);
        for (out) |s| peak = @max(peak, @abs(s));
    }
    try std.testing.expect(peak > 0.05);
    // the cell is DUST's alone: the IT machine started no voice for it
    for (&p.channels, 0..) |*ch, i| {
        if (i == SYN1) try std.testing.expect(!ch.v.active);
    }
    // and the slot really is holding the note the pattern named
    try std.testing.expectEqual(@as(u8, 61), rack.slots[0].note);
}

// ---------------------------------------------- F8 IS THE PANIC KEY (s83)
//
// m64: *"F8 should always kill all audio ... I was jamming with a long
// audiosample, and always have to wait until it stops playing."* Two
// roads were leaking past the stop key, and both are pinned here.

test "stop: the kill silences a long one-shot a release would let ring" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();

    // a LONG one-shot: no loop, no envelope — a plain release leaves it
    // running to its end, which is exactly the complaint
    const N = 132300; // 3 s at 44100
    const data = try gpa.alloc(i16, N);
    defer gpa.free(data);
    for (data, 0..) |*v, i| {
        const ph = @as(f32, @floatFromInt(i)) * 0.05;
        v.* = @intFromFloat(20000.0 * @sin(ph));
    }
    const num = try m.appendSample("long", "long.wav", 44100, 1, data);

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);

    var out: [4800]f32 = undefined; // 50 ms stereo, transport STOPPED
    p.jamPush(true, 61, pl.JAM_RAW_SAMPLE | num);
    @memset(&out, 0);
    p.render(out[0..]);
    try std.testing.expect(peakOf(out[0..]) > 0.01);

    // A RELEASE IS NOT A STOP: half a second later it is still sounding
    p.jamPush(false, pl.JAM_OFF_ALL, 0);
    for (0..10) |_| {
        @memset(&out, 0);
        p.render(out[0..]);
    }
    try std.testing.expect(peakOf(out[0..]) > 0.01);

    // ... and the KILL takes it inside a few ticks, without a hard cut
    p.jamPush(false, pl.JAM_KILL_ALL, 0);
    var quiet = false;
    var i: usize = 0;
    while (i < 20 and !quiet) : (i += 1) {
        @memset(&out, 0);
        p.render(out[0..]);
        if (peakOf(out[0..]) == 0) quiet = true;
    }
    try std.testing.expect(quiet);
    try std.testing.expect(i < 20);
}

test "stop: a DUST slot goes silent when the transport does" {
    const std = @import("std");
    const dust = @import("sid/dust.zig");
    const Cap = struct {
        gate: [3]u8 = @splat(0),
        fn write(ctx: *anyopaque, reg: u8, val: u8, src: dust.Src) void {
            _ = src;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (reg == 4) self.gate[0] = val;
            if (reg == 11) self.gate[1] = val;
            if (reg == 18) self.gate[2] = val;
        }
    };
    var bank: [dust.PATCHES]dust.Patch = @splat(dust.defaultPatch());
    // a wave table is RUNNING: the stop has to take the scan with it,
    // or the slot keeps writing to a chip that is meant to be silent
    bank[0].wave_clock = .{ .len = 2, .rate = 100 };
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x41 };
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x21 };
    var cap = Cap{};
    var slot = dust.Slot{ .bank = &bank, .write_fn = Cap.write, .write_ctx = &cap };

    slot.noteOn(61, 1);
    try std.testing.expect(cap.gate[0] & 1 == 1);

    // the transport's road in (`DustRack.requestReset` sets this word);
    // it is taken at the next span head, before anything else
    slot.reset_request.store(true, .release);
    slot.drain();
    for (0..3) |v| try std.testing.expectEqual(@as(u8, 0), cap.gate[v]);
    try std.testing.expectEqual(@as(?u8, null), slot.scanPos(.wave));
}

/// The loudest sample in a span — the two tests above ask it of the
/// same buffer before and after a kill.
fn peakOf(buf: []const f32) f32 {
    var pk: f32 = 0;
    for (buf) |s| pk = @max(pk, @abs(s));
    return pk;
}

// ------------------------------------------------------- XIII.e THE DIALECT
//
// The SYN column, end to end: the PLAYER reads the vol and fx columns
// and hands them to the synth, and the IT machine never sees a byte of
// it. The engine's own semantics are pinned in `dust.zig`; what these
// pin is the ROAD — the conversion, the tick counting, and the two
// guards the letter needed (a glide is not an arrival; a delayed note
// is still a note).

test "DUST: the SYN column's vol and fx reach the synth, and only it" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const sidrig = @import("sid/rig.zig");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    const SYN1: usize = sidrig.DUST_BASE;
    // row 0: C-5 on D01 at velocity 20, and an SF2 on the same row
    m.patterns[0].cells[SYN1] = .{
        .note = 61,
        .ins = 1,
        .volcmd = .vol,
        .volparam = 20,
    };
    // row 1: Z7F — the macro value, into the slot SFx picked
    m.patterns[0].cells[SYN1 + 64] = .{ .fx = dustm.FX_Z, .fxparam = 0x7F };

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].macros[0] = .{ .dest = .cutoff, .min = 0, .max = 1500 };
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.enabled.store(true, .release);

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.dust[0] = &rack.slots[0];
    p.dust_mask = @as(u64, 1) << @intCast(SYN1);
    p.dust_render_fn = dustrack.DustRack.renderFn;
    p.dust_render_ctx = rack;
    p.playing.store(true, .release);

    var out: [9600]f32 = undefined; // 4800 stereo frames = 5 ticks
    for (0..3) |_| { // ... so three of them cover rows 0 and 1
        @memset(out[0..], 0);
        p.render(out[0..]);
    }
    // THE VOL COLUMN IS VELOCITY: the cell said 20, the slot holds 20
    try std.testing.expectEqual(@as(u8, 20), rack.slots[0].vel);
    // ... and `Zxx` reached macro slot 0 (nothing selected it, so it is
    // the one `SFx` starts on)
    try std.testing.expectEqual(@as(?u8, 0x7F), rack.slots[0].dialMacro(0));
    // the IT machine started no voice for any of it
    try std.testing.expect(!p.channels[SYN1].v.active);
}

test "DUST: SDx delays the whole cell, and a glide is not an arrival" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const sidrig = @import("sid/rig.zig");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std.testing.allocator;

    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    const SYN1: usize = sidrig.DUST_BASE;
    // row 0: a plain note. row 1: the SAME note, three ticks late.
    m.patterns[0].cells[SYN1] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[SYN1 + 64] = .{
        .note = 63,
        .fx = dustm.FX_S,
        .fxparam = 0xD3,
    };

    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].hard_restart = .full; // the restart must follow the delay
    const rack = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(rack);
    rack.init(48000);
    defer rack.deinit();
    try rack.arm(0, &bank, 0, .mos6581, .interpolate);
    rack.enabled.store(true, .release);

    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.dust[0] = &rack.slots[0];
    p.dust_mask = @as(u64, 1) << @intCast(SYN1);
    p.dust_render_fn = dustrack.DustRack.renderFn;
    p.dust_render_ctx = rack;
    p.playing.store(true, .release);

    // one tick at a time (960 samples at 48 kHz, tempo 125): the row-1
    // note must NOT be sounding for the first three of its row's ticks
    var out: [1920]f32 = undefined;
    for (0..6) |_| { // row 0
        @memset(out[0..], 0);
        p.render(out[0..]);
    }
    try std.testing.expectEqual(@as(u8, 61), rack.slots[0].note);
    for (0..3) |_| { // row 1, ticks 0-2: the cell is WAITING
        @memset(out[0..], 0);
        p.render(out[0..]);
        try std.testing.expectEqual(@as(u8, 61), rack.slots[0].note);
    }
    @memset(out[0..], 0);
    p.render(out[0..]); // tick 3: it lands
    try std.testing.expectEqual(@as(u8, 63), rack.slots[0].note);

    // ... and A GLIDE IS NOT AN ARRIVAL: the restart's lookahead must
    // leave a `Gxx` row alone, or the window it spends kills the very
    // note the glide is carrying (measured on the corpus file first).
    m.patterns[0].cells[SYN1 + 64] = .{
        .note = 63,
        .fx = dustm.FX_G,
        .fxparam = 0x20,
    };
    p.restart();
    rack.slots[0].silence();
    p.playing.store(true, .release);
    for (0..12) |_| {
        @memset(out[0..], 0);
        p.render(out[0..]);
    }
    // the note the pattern started is STILL the note that is sounding,
    // and its gate never went down
    try std.testing.expectEqual(@as(u8, 61), rack.slots[0].note);
    try std.testing.expect(rack.slots[0].gate);
    try std.testing.expect(rack.slots[0].fx_cents > 0);
}

// s104's DUSK2 catch (m64's ear on acid-demo2): a synth cell whose fx
// column holds a SEND letter lost its NOTE — dustTick/duskTick took
// the letter for the strip and `continue`d past the rest of the cell.
// The law: only the LETTER is the strip's; the note beside it is
// still the synth's. IT channels and SD columns never had this bug
// (their notes ride other machinery), which is why only the two
// synth families are pinned here.
test "s104: a synth note sharing its row with a SEND letter still fires" {
    const std2 = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const rig = @import("sid/rig.zig");
    const dustm = @import("sid/dust.zig");
    const duskm = @import("sid/dusk.zig");
    const fxm = @import("audio/fx.zig");
    const gpa = std2.testing.allocator;

    const m = try itf.Module.createSeeded(gpa, "send-row");
    defer m.deinit();
    const send_fx = fxm.sendFxByte(.it, @enumFromInt(0)); // unit A's letter
    m.patterns[0].cells[rig.DUSK_BASE] =
        .{ .note = 70, .ins = 1, .fx = send_fx, .fxparam = 0x28 };
    m.patterns[0].cells[rig.DUST_BASE] =
        .{ .note = 70, .ins = 1, .fx = send_fx, .fxparam = 0x28 };

    var kbank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    const flat: [8]f32 = @splat(1.0);
    var ksets: [duskm.PATCHES]duskm.FrameSet =
        @splat(.{ .data = &flat, .frame_len = 8, .frames = 1 });
    var kslot = duskm.Slot{ .bank = &kbank, .sets = &ksets, .sample_rate = 48000.0 };
    var dbank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var dslot = dustm.Slot{ .bank = &dbank };

    var p: pl.Player = undefined;
    p.init(m, 48000);
    p.dusk[0] = &kslot;
    p.dusk_mask = @as(u64, 1) << @intCast(rig.DUSK_BASE);
    p.dust[0] = &dslot;
    p.dust_mask = @as(u64, 1) << @intCast(rig.DUST_BASE);
    p.playing.store(true, .release);
    var buf: [1024]f32 = @splat(0);
    p.render(&buf);

    // the DUSK note fired (an instance is live in the pool)...
    var live: usize = 0;
    for (&kslot.pool) |*i| {
        if (i.live()) live += 1;
    }
    try std2.testing.expectEqual(@as(usize, 1), live);
    // ... and the DUST note too (gate up on the held note)
    try std2.testing.expect(dslot.gate);
    try std2.testing.expectEqual(@as(u8, 70), dslot.note);
}

// s104: the bounce audition plays at UNITY — its buffer is a finished
// MIX, and the voice chain scaling it a second time made the preview
// ~-20 dB quieter than F5 at MV 48 (m64: "sounds less loud than when
// I press F5 or F6"). The dialogs' auditions stay on the voice chain
// by design: a FILE auditions as an instrument would play.
test "s104: a unity preview reproduces the buffer's level; dialogs stay scaled" {
    const std2 = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std2.testing.allocator;
    const m = try itf.Module.createEmpty(gpa, "t");
    defer m.deinit();
    m.mix_vol = 48; // the corpus songs' own MV — the loudest tell
    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);

    var sq: [16000]i16 = undefined; // stereo interleaved square
    for (&sq, 0..) |*s, i| s.* = if (((i / 2) / 40) % 2 == 0) 20000 else -20000;
    p.preview_smp[0] = .{
        .flags = .{ .has_data = true, .bits16 = true, .stereo = true },
        .length = sq.len / 2,
        .c5speed = 48000,
        .channels = 2,
        .data = &sq,
    };
    p.preview_unity[0] = true;
    p.jamPush(true, 61, pl.JAM_RAW_SAMPLE | pl.JAM_PREVIEW_BASE);
    var out: [2048]f32 = @splat(0);
    p.render(&out); // ramp-in span
    @memset(&out, 0);
    p.render(&out); // steady
    var pk: f32 = 0;
    for (&out) |v| pk = @max(pk, @abs(v));
    // 20000/32768 = 0.610 — unity hands the mix back 1:1
    try std2.testing.expectApproxEqAbs(@as(f32, 20000.0 / 32768.0), pk, 0.03);

    // the same buffer WITHOUT unity: the voice chain applies
    p.jamPush(false, pl.JAM_KILL_ALL, 0);
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        @memset(&out, 0);
        p.render(&out); // the kill's brisk fade dies out
    }
    p.preview_unity[0] = false;
    p.jamPush(true, 61, pl.JAM_RAW_SAMPLE | pl.JAM_PREVIEW_BASE);
    @memset(&out, 0);
    p.render(&out);
    @memset(&out, 0);
    p.render(&out);
    var pk2: f32 = 0;
    for (&out) |v| pk2 = @max(pk2, @abs(v));
    try std2.testing.expect(pk2 > 0.001); // it still sounds...
    try std2.testing.expect(pk2 < pk * 0.25); // ... on the scaled road
}

// XIX THE SONG LEVEL (s117) — IT's GV and MV are the WHOLE song's.
// The law's three facts: exactly 1.0 at the fresh-duet defaults (so
// every pre-XIX render is byte-identical — dust-ab/dusk-ab are the
// proof at scale), the same +8.5 dB at MV 128 the voice chain's own
// MV/128 term gives a sample, and GV halves it at 64.
test "XIX: the song level is 1.0 to the bit at GV 128 / MV 48" {
    const std2 = @import("std");
    const pl = @import("player/player.zig");
    try std2.testing.expectEqual(@as(f32, 1.0), pl.songLevelOf(128, 48));
    try std2.testing.expectApproxEqAbs(@as(f32, 128.0 / 48.0), pl.songLevelOf(128, 128), 1e-6);
    try std2.testing.expectApproxEqAbs(@as(f32, 0.5), pl.songLevelOf(64, 48), 1e-6);
    try std2.testing.expectEqual(@as(f32, 0.0), pl.songLevelOf(0, 48));
    try std2.testing.expectEqual(@as(f32, 0.0), pl.songLevelOf(128, 0));
    // a Vxx past 128 is clamped like the effect itself is
    try std2.testing.expectEqual(@as(f32, 1.0), pl.songLevelOf(200, 48));
}

// ... and a rack takes it at the SOURCE: two identical DUST racks, one
// rendered at unity and one at x2, and every sample of the second is
// twice the first (the DC blocker and a bypassed strip are linear).
test "XIX: a rack renders at the song level, sample for sample" {
    const std2 = @import("std");
    const dustm = @import("sid/dust.zig");
    const dustrack = @import("sid/dustrack.zig");
    const gpa = std2.testing.allocator;
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const a = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(a);
    const b = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(b);
    a.init(48000);
    defer a.deinit();
    b.init(48000);
    defer b.deinit();
    for ([_]*dustrack.DustRack{ a, b }) |r| {
        r.enabled.store(true, .release);
        try r.arm(0, &bank, 0, .mos6581, .interpolate);
        r.slots[0].pushNoteOn(61, 1);
    }
    var oa: [4800]f32 = @splat(0);
    var ob: [4800]f32 = @splat(0);
    var peak: f32 = 0;
    for (0..4) |_| {
        @memset(oa[0..], 0);
        @memset(ob[0..], 0);
        a.render(oa[0..], .{}); // the default level = 1.0
        b.renderAt(ob[0..], .{}, 2.0);
        for (oa, ob) |x, y| {
            peak = @max(peak, @abs(x));
            try std2.testing.expectApproxEqAbs(x * 2.0, y, 1e-5);
        }
    }
    try std2.testing.expect(peak > 0.05); // and it was sounding
}

// ... and the player HANDS it over: the hook sees GV x MV, the MV from
// the module and the GV live — the cockpit's want lands at the next
// render head exactly as a Vxx would, so a knob never waits for F5.
test "XIX: the render hook carries the song level, GV live through the want" {
    const std2 = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const fxm = @import("audio/fx.zig");
    const gpa = std2.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t"); // one pattern, so it PLAYS
    defer m.deinit();
    m.mix_vol = 128;
    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    const Seen = struct {
        var level: f32 = -1;
        fn hook(_: *anyopaque, _: []f32, _: fxm.Taps, level_in: f32) void {
            level = level_in;
        }
    };
    var dummy: u8 = 0;
    p.sid_render_fn = Seen.hook;
    p.sid_render_ctx = @ptrCast(&dummy);
    var out: [512]f32 = @splat(0);
    p.render(&out); // stopped: the idle road renders the racks too
    try std2.testing.expectApproxEqAbs(@as(f32, 128.0 / 48.0), Seen.level, 1e-6);
    // the cockpit turns GV down to 64 while nothing is playing
    p.gv_want.store(64, .release);
    p.render(&out);
    try std2.testing.expectApproxEqAbs(@as(f32, 0.5 * 128.0 / 48.0), Seen.level, 1e-6);
    // ... and the want is consumed, not re-applied
    try std2.testing.expectEqual(pl.NO_GV_WANT, p.gv_want.load(.acquire));
    // playing: mixSpan's road hands the same number over
    p.playing.store(true, .release);
    Seen.level = -1;
    p.render(&out);
    try std2.testing.expectApproxEqAbs(@as(f32, 0.5 * 128.0 / 48.0), Seen.level, 1e-6);
    // restart re-reads the header's GV (128): a rewind forgets a Vxx, as IT does
    p.reset_request.store(true, .release);
    Seen.level = -1;
    p.render(&out);
    try std2.testing.expectApproxEqAbs(@as(f32, 128.0 / 48.0), Seen.level, 1e-6);
}

// XVIII THE PROBE through THE SID ENGINE, on EVERY strip path. The chip
// renderer walks one of four roads per chip — bypass, fader, EQ, and
// M32's SENDING path, which `continue`s out of the loop before its foot
// — and s115a wired the probe's push AT THE FOOT. So a chip with a send
// dialed never fed the scope: "chip 1  C-4  free run  silent" while the
// note sounded (m64, s119, a .zon sending both chips to the reverb),
// and nothing in `zig build test` could see it because no test ever
// armed the probe at a chip. This one does, on all four roads, through
// a real reSID: the ring must advance by exactly the rendered frames,
// and carry the strip the meter sees (the same peak, non-silent).
test "s119: the SID probe feeds the scope on every strip path, the SENDING one included" {
    const std2 = @import("std");
    const sidm = @import("sid/engine.zig");
    const tapm = @import("audio/tap.zig");
    const fxm = @import("audio/fx.zig");
    const gpa = std2.testing.allocator;

    const eng = try gpa.create(sidm.SidEngine);
    defer gpa.destroy(eng);
    eng.init(48000);
    defer eng.deinit();
    eng.enabled.store(true, .release);
    try eng.setSid(0, .mos6581, .fast);
    // a sounding voice on chip 0: pulse, gate on, instant attack, full
    // sustain — the same note the whole way through the four roads
    eng.write(0, 0x18, 0x0F); // volume
    eng.write(0, 0x00, 0x00);
    eng.write(0, 0x01, 0x20); // freq
    eng.write(0, 0x02, 0x00);
    eng.write(0, 0x03, 0x08); // pulse width
    eng.write(0, 0x05, 0x00);
    eng.write(0, 0x06, 0xF0); // AD / SR
    eng.write(0, 0x04, 0x41); // pulse + gate

    // XXI.a: the probe is an instance the Engine hands its renderers
    var probe = tapm.Probe{};
    eng.wireProbe(&probe);
    _ = probe.arm(.sid_chip, 0);

    // one render span, held whole by the probe's ring: 480 frames, or
    // a small build's span or ring if either is shorter (XXIX.B5)
    const FRAMES: usize = @min(480, @min(tapm.RING_FRAMES, @import("audio/dsp.zig").SPAN_FRAMES));
    var out: [FRAMES * 2]f32 = undefined;
    var bus: [FRAMES * 2]f32 = undefined;
    var ring: [FRAMES * 2]f32 = undefined;
    const Road = enum { bypass, fader, eq, sending };
    for ([_]Road{ .bypass, .fader, .eq, .sending }) |road| {
        // dial the road — every other stage at its born (bypassed) state
        eng.chip_on[0] = false;
        eng.chip_eq[0].config(48000, &.{ .on = false });
        eng.chip_sending[0] = false;
        eng.chip_send[0] = @splat(0);
        var taps: fxm.Taps = .{};
        switch (road) {
            .bypass => {},
            .fader => {
                eng.chip_on[0] = true;
                eng.chip_tgt[0] = 0.5;
                eng.chip_ramp[0].snap(0.5);
            },
            .eq => eng.chip_eq[0].config(48000, &.{ .on = true, .lo_db = 3 }),
            .sending => {
                // M32's road: a live bus, a dialed send — THE path that
                // skipped the probe until s119
                eng.chip_sending[0] = true;
                eng.chip_send[0][0] = 0.5;
                @memset(bus[0..], 0);
                taps = .{ .any = true };
                taps.bus[0] = bus[0..];
            },
        }
        // let the road's state settle (ramps, biquads) before measuring
        @memset(out[0..], 0);
        eng.render(out[0..], taps);
        const before = probe.ring.wpos.load(.acquire);
        _ = eng.chip_peak_pub[0].swap(0, .monotonic);
        @memset(out[0..], 0);
        if (road == .sending) @memset(bus[0..], 0);
        eng.render(out[0..], taps);
        // THE PIN: the ring moved by exactly this span, on this road
        const after = probe.ring.wpos.load(.acquire);
        if (after - before != FRAMES) {
            std2.debug.print("road {s}: the probe advanced {d} frames, expected {d}\n", .{
                @tagName(road), after - before, FRAMES,
            });
            return error.ProbeDidNotMove;
        }
        // ... and what it carries is the STRIP the meter scanned: the
        // chip's mono signal post-EQ post-fader pre-pan, so its peak is
        // the meter's own number, and it is not silence
        probe.ring.copyLatestSince(ring[0..], before);
        var ring_peak: f32 = 0;
        for (ring) |s| ring_peak = @max(ring_peak, @abs(s));
        const meter: f32 = @bitCast(eng.chip_peak_pub[0].load(.monotonic));
        try std2.testing.expect(ring_peak > 0.01);
        try std2.testing.expectApproxEqAbs(meter, ring_peak, 1e-6);
        // the mix still got the chip (the probe is a READ, never a detour)
        var mix_peak: f32 = 0;
        for (out) |s| mix_peak = @max(mix_peak, @abs(s));
        try std2.testing.expect(mix_peak > 0.01);
        if (road == .sending) {
            // ... and so did the bus: the sending road really ran
            var bus_peak: f32 = 0;
            for (bus) |s| bus_peak = @max(bus_peak, @abs(s));
            try std2.testing.expect(bus_peak > 0.005);
        }
    }
}

// XXI.d — THE CHUNK-INDEPENDENCE LAW reaches the chips (DESIGN-LIBDUET
// § 7.4): a host may render in any buffer size and get the same bytes.
// Two bisect pins under the graph-level one: the bare chip, then the
// rack around it.
fn chipSaw(s: anytype) void {
    s.write(24, 0x0F); // volume
    s.write(0, 0x00);
    s.write(1, 0x1C);
    s.write(5, 0x22);
    s.write(6, 0x8C);
    s.write(4, 0x21); // saw, gate on
}

test "XXI.d: a bare reSID chip renders the same samples whatever the call size" {
    const eng = @import("sid/engine.zig");
    var a = try eng.Sid.init(.mos8580, .interpolate, 48000);
    defer a.deinit();
    var b = try eng.Sid.init(.mos8580, .interpolate, 48000);
    defer b.deinit();
    chipSaw(&a);
    chipSaw(&b);
    var big: [8192]i16 = undefined;
    var small: [8192]i16 = undefined;
    a.render(&big);
    var off: usize = 0;
    while (off < small.len) : (off += 100) b.render(small[off..@min(off + 100, small.len)]);
    try @import("std").testing.expectEqualSlices(i16, &big, &small);
}

test "XXI.d: the SID rack renders the same samples whatever the span size" {
    const std = @import("std");
    const eng = @import("sid/engine.zig");
    var a: eng.SidEngine = undefined;
    a.init(48000);
    defer a.deinit();
    var b: eng.SidEngine = undefined;
    b.init(48000);
    defer b.deinit();
    _ = try a.addSid(.mos8580, .interpolate);
    _ = try b.addSid(.mos8580, .interpolate);
    a.enabled.store(true, .release);
    b.enabled.store(true, .release);
    for (0..3) |v| {
        const base: u8 = @intCast(v * 7);
        for ([_]*eng.SidEngine{ &a, &b }) |e| {
            e.write(0, base + 0, 0x00);
            e.write(0, base + 1, @as(u8, 0x1C) >> @intCast(v));
            e.write(0, base + 5, 0x22);
            e.write(0, base + 6, 0x8C);
            e.write(0, base + 4, 0x21);
        }
    }
    a.write(0, 24, 0x0F);
    b.write(0, 24, 0x0F);
    var big: [8192 * 2]f32 = @splat(0);
    var small: [8192 * 2]f32 = @splat(0);
    a.renderAt(&big, .{}, 1.0);
    var off: usize = 0;
    while (off < small.len) : (off += 100 * 2) b.renderAt(small[off..@min(off + 100 * 2, small.len)], .{}, 1.0);
    try std.testing.expectEqualSlices(f32, &big, &small);
}

test "XXIX.B2: the DUST rack built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig), the DUST rack's: see the SID engine's below
    const std = @import("std");
    const dustrack = @import("sid/dustrack.zig");
    const inplace = @import("inplace.zig");
    const gpa = std.testing.allocator;
    const a = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(a);
    const b = try gpa.create(dustrack.DustRack);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    a.init(44100);
    b.* = .{ .sample_rate = 44100 };
    for (&b.dc) |*d| d.config(44100);
    try inplace.expectSame(dustrack.DustRack, a, b);
}

test "XXIX.B2: the SID engine built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig): different garbage under each copy, one
    // built through the pointer, one by the literal plus what `init`
    // derives (the DC blockers' corner) — the way `init` returned it BY
    // VALUE until XXIX.B2. `undefined` scratch is skipped.
    const std = @import("std");
    const sidm = @import("sid/engine.zig");
    const inplace = @import("inplace.zig");
    const gpa = std.testing.allocator;
    const a = try gpa.create(sidm.SidEngine);
    defer gpa.destroy(a);
    const b = try gpa.create(sidm.SidEngine);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    a.init(44100);
    b.* = .{ .sample_rate = 44100 };
    for (&b.chip_dc) |*d| d.config(44100);
    try inplace.expectSame(sidm.SidEngine, a, b);
}

// XXV.k/4 THE CHIPS' DC — internal_docs/BACKLOG.md's top shelf since
// s138, and the reason the baseline tag moved. reSID's external filter
// exists to high-pass the mixer's offset away at ~16.7 Hz, but it steps
// that filter in INTEGERS (`w0hp*delta_t*(Vlp - Vhp) >> 20`,
// vendor/resid/extfilt.cc), so under about 10000 of a 734400 full scale
// the step truncates to ZERO and the offset STICKS FOREVER.
//
// The minimal case is a 6581 with nothing playing: write $18 = $0F
// (volume max, no filter, no voices) and the chip emits a CONSTANT
// +1044.9 of 32768 -- 3.2 % of full scale, for as long as you render.
// That is not a stop artifact and not a transient; it rides every
// render, eats that headroom, and pours into any send the strip feeds.
// One DcBlock per chip strip, at the strip's head, takes it out.
test "XXV.k: the chip strip blocks DC, and the raw chip proves there is some" {
    const std = @import("std");
    const sidm = @import("sid/engine.zig");
    const gpa = std.testing.allocator;

    // ---- THE RAW CHIP: a constant, and it never decays.
    var raw = try sidm.Sid.init(.mos6581, .interpolate, 48000);
    defer raw.deinit();
    raw.write(24, 0x0F);
    var ibuf: [4800]i16 = undefined;
    var sum: f64 = 0;
    var n: usize = 0;
    for (0..10) |_| {
        raw.render(ibuf[0..]);
        for (ibuf) |v| {
            sum += @floatFromInt(v);
            n += 1;
        }
    }
    const raw_dc = sum / @as(f64, @floatFromInt(n)) / 32768.0;
    try std.testing.expect(raw_dc > 0.03); // measured 0.0319 = +1044.9

    // ---- THE STRIP: the same chip through the engine, and the mean
    // lands on zero. The first buffer carries the blocker's own
    // settling, so the pin reads the SECOND second onward -- a DC
    // blocker is a filter, not a subtraction.
    const eng = try gpa.create(sidm.SidEngine);
    defer gpa.destroy(eng);
    eng.init(48000);
    defer eng.deinit();
    eng.enabled.store(true, .release);
    _ = try eng.addSid(.mos6581, .interpolate);
    eng.write(0, 24, 0x0F);
    var fbuf: [9600]f32 = undefined;
    @memset(fbuf[0..], 0);
    eng.render(fbuf[0..], .{}); // 4800 frames of settling, discarded
    sum = 0;
    n = 0;
    for (0..10) |_| {
        @memset(fbuf[0..], 0);
        eng.render(fbuf[0..], .{});
        var i: usize = 0;
        while (i < fbuf.len) : (i += 2) {
            sum += fbuf[i];
            n += 1;
        }
    }
    const strip_dc = @abs(sum / @as(f64, @floatFromInt(n)));
    // the raw offset arrives at the strip scaled by gain*level
    const scaled = raw_dc * eng.gain;
    try std.testing.expect(strip_dc < scaled / 100.0);

    // ---- AND IT IS RING STATE: both flushes clear it, like the EQ's.
    eng.flushStrips();
    try std.testing.expectEqual(@as(f32, 0), eng.chip_dc[0].y1);
    eng.render(fbuf[0..], .{});
    try std.testing.expect(eng.chip_dc[0].y1 != 0);
    eng.resetAll();
    try std.testing.expectEqual(@as(f32, 0), eng.chip_dc[0].y1);

    // ---- CONFIGURED AT init, AT DUST'S OWN CUTOFF (one unit, one
    // number): r = 1 - 2*pi*5/rate.
    const want: f32 = 1.0 - (2.0 * std.math.pi * 5.0 / 48000.0);
    try std.testing.expectApproxEqAbs(want, eng.chip_dc[0].r, 1e-7);
}
