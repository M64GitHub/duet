//! FLOW (XXXV.4) through the real Engine: a song plays, a slot changes between
//! two buffers, and it plays on. What main.zig's `Edit` does around an edit is
//! done here by hand: `Before.take`, the edit, `edited`, the frames.
//!
//! The song has every kind of column. A buffer is 480 frames, half a tick.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swinst = duet.sid.swinst;
const sidrig = duet.sid.rig;
const duskm = duet.sid.dusk;
const Song = duet.song.Song;
const Engine = duet.Engine;
const undo = @import("undo.zig");
const stepland = @import("stepland.zig");
const Kind = undo.RackKind;
const t = std.testing;

const BUF = 480;
const PCM1 = 0;
const PCM2 = 1;
const PCM3 = 2;

fn put(m: *itf.Module, row: usize, chan: usize, c: itf.Cell) void {
    m.patterns[0].cells[row * itf.MAX_CHANNELS + chan] = c;
}

/// Two samples that ring forever, one that a K## reads, notes with a number and
/// notes without one, on a PCM, a SID, a DUST and a DUSK column.
fn song(instruments: bool) !*Song {
    const m = try itf.Module.createSeeded(t.allocator, "flow");
    const doc = blk: {
        errdefer m.deinit();
        break :blk try Song.create(t.allocator);
    };
    errdefer doc.destroy();
    doc.module = m;
    var dc: [4000]i16 = @splat(16000); // a stop dead is a step in it
    _ = try m.appendSample("dc", "", 8363, 1, &dc);
    var sq: [4000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 12000 else -12000;
    _ = try m.appendSample("square", "", 8363, 1, &sq);
    for (&sq, 0..) |*s, i| s.* = @intCast(@as(i32, @intCast((i * 37) % 24000)) - 12000);
    _ = try m.appendSample("frames", "", 8363, 1, &sq);
    for (m.samples[0..2]) |*s| {
        s.flags.loop = true;
        s.loop_end = s.length;
    }
    if (instruments) for (1..4) |n| {
        _ = try m.appendInstrument("i", @intCast(n));
    };
    m.flags.instruments = instruments;
    doc.rig.it_channels = 4;
    doc.rig.chips[0].model = .mos8580;
    doc.rig.dust[0] = .{ .on = true, .patch = 0 };
    doc.rig.dusk[0] = .{ .on = true, .patch = 0 };
    doc.rig.dusk[1] = .{ .on = true, .patch = 1 };
    // two of each that nobody takes for one another, tables running
    for ([_][]const u8{ "arp-major", "bass-funkfil" }, doc.swi_pool.insts[0..2]) |name, *ins| {
        var pb: [64]u8 = undefined;
        const bytes = try std.fs.cwd().readFileAlloc(t.allocator, try std.fmt.bufPrint(&pb, "tests/corpus/sid-wizard/{s}.swi", .{name}), 4096);
        defer t.allocator.free(bytes);
        ins.* = try swinst.parseSwiFile(bytes);
    }
    doc.dust_bank[1].adsr = @splat(0x22F9);
    doc.dusk_bank[0].sample = 3;
    doc.dusk_bank[1].amp = 30;
    put(m, 0, PCM1, .{ .note = 61, .ins = 1 });
    put(m, 0, PCM2, .{ .note = 61, .ins = 2 });
    for ([_]u8{ 52, sidrig.DUST_BASE, sidrig.DUSK_BASE, sidrig.DUSK_BASE + 1 }) |c|
        put(m, 0, c, .{ .note = 49, .ins = if (c == sidrig.DUSK_BASE + 1) 2 else 1 });
    // no number: what the column played last
    for ([_]u8{ PCM1, PCM2, 52, sidrig.DUST_BASE, sidrig.DUSK_BASE, sidrig.DUSK_BASE + 1 }, 0..) |c, i| {
        put(m, 2 + i % 2, c, .{ .note = 56 });
        put(m, 6, c, .{ .note = 52 });
    }
    return doc;
}

const Deck = struct {
    doc: *Song,
    eng: *Engine,
    store: undo.Store,
    out: std.ArrayList(f32) = .{},
    was: Engine.Before = undefined,

    fn init(self: *Deck, doc: *Song) !void {
        self.* = .{ .doc = doc, .eng = try Engine.create(t.allocator, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .send_fx = false }), .store = undo.Store.init(t.allocator) };
        self.eng.start();
    }
    fn deinit(self: *Deck) void {
        self.out.deinit(t.allocator);
        self.store.deinit();
        self.eng.destroy();
        self.doc.destroy();
    }
    fn play(self: *Deck, buffers: usize) !void {
        for (0..buffers) |_| {
            const at = try self.out.addManyAsSlice(t.allocator, BUF * 2);
            self.eng.render(at);
        }
    }
    fn begin(self: *Deck) void {
        self.was.take(self.doc);
    }
    fn end(self: *Deck, moved: ?Engine.Moved) void {
        self.eng.edited(&self.was, moved);
        const which = self.eng.staleFrames();
        if (which == 0) return;
        var made: Engine.Frames = .{};
        self.eng.makeFrames(&made, which);
        self.eng.takeFrames(&made);
    }
    fn move(self: *Deck, kind: Kind, a: u8, b: u8, cells: bool) !void {
        self.begin();
        try stepland.moveSlot(t.allocator, self.doc, &self.store, kind, a, b, cells, 0);
        self.end(.{ .list = stepland.listOf(kind), .a = a, .b = b, .cells = cells });
    }
    fn back(self: *Deck, scope: undo.Scope, dir: undo.Dir) !void {
        const step = self.store.take(scope, dir) orelse return;
        var gated = false;
        var it = step;
        while (it.next()) |x| gated = gated or stepland.needsGate(x.rec);
        try t.expect(gated);
        self.begin();
        try t.expect(stepland.putAll(self.doc, &self.store, step));
        self.end(stepland.movedBy(step));
    }
};

fn expectSame(a: *const Deck, b: *const Deck) !void {
    try t.expectEqual(a.out.items.len, b.out.items.len);
    for (a.out.items, b.out.items, 0..) |x, y, i| if (x != y) {
        std.debug.print("buffer {d}, sample {d}: {d} != {d}\n", .{ i / (2 * BUF), i % (2 * BUF), x, y });
        return error.TestUnexpectedResult;
    };
}

test "XXXV.4: slots nothing plays change under a song, and its samples are the ones of a song nothing changed" {
    var a: Deck = undefined;
    try a.init(try song(true));
    defer a.deinit();
    var b: Deck = undefined;
    try b.init(try song(true));
    defer b.deinit();
    const m = b.doc.module.?;
    var loud: [900]i16 = @splat(-9000);
    for (0..24) |k| {
        try a.play(5);
        try b.play(5);
        b.begin();
        switch (k % 6) {
            0 => _ = try m.appendSampleAt(20 + k, "new", "", 8000, 1, &loud),
            1 => _ = try m.appendInstrument("new", 21),
            2 => b.doc.swi_pool.insts[9] = swinst.defaultInstrument(),
            3 => b.doc.dust_bank[9].pw = .{ @intCast(k), 1, 2 },
            4 => { // a K## that asks for frames of its own
                b.doc.dusk_bank[9].sample = 21;
                b.doc.dusk_bank[9].frame_len = 128;
            },
            else => try m.clearSample(20 + k - 5),
        }
        b.end(null);
    }
    try a.play(60);
    try b.play(60);
    try expectSame(&a, &b);
}

test "XXXV.4: another sound in a P## ends its notes soft, and no others" {
    for ([_]bool{ false, true }) |instruments| {
        const doc = try song(instruments);
        // nothing else in the room: the DC of P01 is what one hears
        for (doc.module.?.patterns[0].cells, 0..) |*c, i| {
            if (i % itf.MAX_CHANNELS > PCM2) c.* = .{};
        }
        var d: Deck = undefined;
        try d.init(doc);
        defer d.deinit();
        const p = d.eng.player.?;
        const m = d.doc.module.?;
        d.eng.setMute(.{ .channel = PCM2 }, true);
        try d.play(23);
        const at = d.out.items.len;
        const stood = d.out.items[at - 2];
        try t.expect(stood > 0.05);
        const v2 = p.channels[PCM2].v;
        try t.expect(p.channels[PCM1].v.active and v2.active);

        d.begin();
        var new: [500]i16 = @splat(-16000);
        _ = try m.appendSampleAt(0, "other", "", 8363, 1, &new);
        d.end(null);
        try t.expect(!p.channels[PCM1].v.active);
        try t.expect(std.meta.eql(v2, p.channels[PCM2].v)); // not a bit of it
        try d.play(2);
        // from where it stood to nothing in 46 samples, never a step
        const after = d.out.items[at..];
        var last = stood;
        for (0..200) |i| {
            try t.expect(after[2 * i] <= last + 1e-6 and last - after[2 * i] < stood / 30);
            last = after[2 * i];
        }
        try t.expectApproxEqAbs(@as(f32, 0), last, 1e-4);
        try t.expect(after[2 * 20] > stood / 4); // ... and not dead at once
        for (&p.bg) |*v| try t.expect(!v.active);
        // the next note of the column plays what stands there now
        while (!p.channels[PCM1].v.active) try d.play(1);
        try t.expect(p.channels[PCM1].v.smp == &m.samples[0]);
        try d.play(1);
        try t.expect(d.out.items[d.out.items.len - 2] < -0.02);
    }
}

test "XXXV.4: I##, S## and D## change under their notes and end none" {
    var d: Deck = undefined;
    try d.init(try song(true));
    defer d.deinit();
    const p = d.eng.player.?;
    try d.play(3);
    const smp = p.channels[PCM1].v.smp;
    const gate = d.eng.dust.?.slots[0].gate;
    try t.expect(gate and d.eng.live.chips[0].hybrid.chip.voices[0].inst != null);
    d.begin();
    try d.doc.module.?.clearInstrument(0);
    d.doc.swi_pool.insts[0] = swinst.blankInstrument();
    d.doc.dust_bank[0].pw = .{ 9, 9, 9 };
    d.end(null);
    try t.expect(p.channels[PCM1].v.active and p.channels[PCM1].v.smp == smp);
    try t.expect(d.eng.dust.?.slots[0].gate);
    try t.expect(d.eng.live.chips[0].hybrid.chip.voices[0].inst != null);
    try d.play(100);
}

test "XXXV.4: a K## whose sample changed gets its frames, its notes end on the old ones, the others ring on" {
    var d: Deck = undefined;
    try d.init(try song(false));
    defer d.deinit();
    const m = d.doc.module.?;
    const rack = d.eng.dusk.?;
    try t.expectEqual(@as(u32, 0), d.eng.staleFrames());
    try d.play(3);
    const old = rack.sets[0].data;
    try t.expect(rack.slots[0].readsFrames(old) and rack.slots[1].anyLive());
    var new: [3000]i16 = @splat(8000);
    d.begin();
    _ = try m.appendSampleAt(2, "new", "", 8363, 1, &new);
    try t.expectEqual(@as(u32, 1), d.eng.staleFrames()); // K01, and not K02
    d.end(null);
    try t.expectEqual(@as(u32, 0), d.eng.staleFrames());
    try t.expectApproxEqAbs(@as(f32, 8000.0 / 32768.0), rack.sets[0].data[0], 1e-6);
    try t.expect(rack.slots[0].readsFrames(old)); // still falling
    try d.play(2); // 20 ms
    try t.expect(!rack.slots[0].readsFrames(old) and rack.slots[1].anyLive());
    while (!rack.slots[0].anyLive()) try d.play(1);
    try t.expect(rack.slots[0].readsFrames(rack.sets[0].data));
    // twice in the same moment: the first ones have to go at once
    for (0..3) |k| {
        d.begin();
        d.doc.dusk_bank[0].frame_len = @as(u16, 64) << @intCast(k);
        d.end(null);
    }
    try d.play(4);
    // frames that were built and are not wanted any more
    d.doc.dusk_bank[0].frame_len = 256;
    var made: Engine.Frames = .{};
    d.eng.makeFrames(&made, d.eng.staleFrames());
    made.deinit(t.allocator);
}

test "XXXV.4: MOVE TO and its ^Z under a playing song are not heard at all" {
    const Case = struct { kind: Kind, ins: bool, a: u8, b: u8 };
    for ([_]Case{
        .{ .kind = .sample, .ins = false, .a = 0, .b = 40 }, // a P## its notes name
        .{ .kind = .sample, .ins = true, .a = 0, .b = 1 }, // ... an I## plays
        .{ .kind = .sample, .ins = true, .a = 2, .b = 9 }, // ... a K## reads
        .{ .kind = .instrument, .ins = true, .a = 0, .b = 1 },
        .{ .kind = .swi, .ins = false, .a = 0, .b = 1 },
        .{ .kind = .dust, .ins = false, .a = 0, .b = 1 },
        .{ .kind = .dusk, .ins = false, .a = 0, .b = 1 },
    }) |c| {
        errdefer std.debug.print("{s} {d} <-> {d}\n", .{ @tagName(c.kind), c.a, c.b });
        var a: Deck = undefined;
        try a.init(try song(c.ins));
        defer a.deinit();
        var b: Deck = undefined;
        try b.init(try song(c.ins));
        defer b.deinit();
        for ([_]usize{ 5, 26, 38, 60 }, 0..) |n, k| { // under the notes, between two rows, before a row's own tick
            try a.play(n);
            try b.play(n);
            switch (k) {
                0 => try b.move(c.kind, c.a, c.b, true),
                1, 3 => try b.back(undo.slotScope(c.kind, c.a), .undo),
                else => try b.back(undo.slotScope(c.kind, c.a), .redo),
            }
        }
        try a.play(200); // the pattern again
        try b.play(200);
        try expectSame(&a, &b);
    }
}

test "XXXV.4: MOVE TO in a .swm that plays is not heard either" {
    const bytes = try std.fs.cwd().readFileAlloc(t.allocator, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer t.allocator.free(bytes);
    var d: [2]Deck = undefined;
    for (&d) |*x| try x.init(try Song.open(t.allocator, bytes, .swm, null, null));
    defer for (&d) |*x| x.deinit();
    for (0..6) |k| {
        for (&d) |*x| try x.play(37);
        if (k == 0) try d[1].move(.swm_inst, 0, 2, true) else try d[1].back(undo.slotScope(.swm_inst, 0), if (k % 2 == 1) .undo else .redo);
    }
    for (&d) |*x| try x.play(300);
    try expectSame(&d[0], &d[1]);
}

test "XXXV.4: a synth slot's own patch comes back with ^Z, under its column" {
    var d: Deck = undefined;
    try d.init(try song(false));
    defer d.deinit();
    try d.play(3);
    d.begin();
    d.doc.rig.dust[0].patch = 7;
    d.doc.rig.dusk[1].patch = 8;
    d.end(null);
    try t.expectEqual(@as(u8, 7), d.eng.dust.?.slots[0].patch_idx);
    try t.expectEqual(@as(u8, 8), d.eng.dusk.?.slots[1].patch_idx);
    try t.expectEqual(@as(u8, 0), d.eng.dusk.?.slots[0].patch_idx); // not asked
    try d.play(3);
}

test "XXXV.4: 200 random edits, undos and redos under a playing song" {
    for (0..3) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var rng = std.Random.DefaultPrng.init(0x35_04 + seed);
        const r = rng.random();
        var d: Deck = undefined;
        try d.init(try song(seed == 1));
        defer d.deinit();
        const m = d.doc.module.?;
        var pcm: [3000]i16 = undefined;
        for (&pcm) |*x| x.* = r.int(i16);
        const kinds = [_]Kind{ .sample, .instrument, .swi, .dust, .dusk };
        for (0..200) |_| {
            try d.play(r.uintLessThan(usize, 4));
            const kind = kinds[r.uintLessThan(usize, kinds.len)];
            const at = r.uintLessThan(u8, 4);
            switch (r.uintLessThan(u8, 9)) {
                0 => try d.move(kind, at, (at + 1 + r.uintLessThan(u8, 3)) % 6, r.boolean()),
                1 => {
                    d.begin();
                    _ = stepland.clearSlot(t.allocator, d.doc, &d.store, kind, at, r.boolean(), 0);
                    d.end(null);
                },
                2, 3 => { // a sound comes into the slot, mono or stereo, loop or none
                    var slots = stepland.Slots{ .gpa = t.allocator };
                    defer slots.deinit();
                    try slots.keep(d.doc, .sample, at);
                    const ch = 1 + r.uintLessThan(u8, 2);
                    const n = 1 + r.uintLessThan(usize, 1400);
                    d.begin();
                    _ = try m.appendSampleAt(at, "r", "", 4000 + r.uintLessThan(u32, 40000), ch, pcm[0 .. n * ch]);
                    m.samples[at].flags.loop = r.boolean();
                    m.samples[at].loop_end = m.samples[at].length;
                    d.end(null);
                    slots.record(d.doc, &d.store, .rack_set, 0);
                },
                4 => {
                    d.begin();
                    _ = stepland.lengthCells(d.doc, &d.store, 0, 1 + r.uintLessThan(u16, 100), 0);
                    d.end(null);
                },
                5 => {
                    d.doc.dusk_bank[at].sample = r.uintLessThan(u8, 6);
                    d.doc.dusk_bank[at].frame_len = r.uintLessThan(u16, 700);
                    d.begin();
                    d.end(null);
                },
                6, 7 => d.back(undo.slotScope(kind, at), if (r.boolean()) .undo else .redo) catch |e| switch (e) {
                    error.TestUnexpectedResult => {}, // a line that no longer fits is dropped
                    else => return e,
                },
                else => d.back(.{ .it_pattern = 0 }, if (r.boolean()) .undo else .redo) catch {},
            }
            d.out.clearRetainingCapacity();
        }
        try t.expect(d.eng.isPlaying());
        try d.play(400);
        for (d.out.items) |x| try t.expect(std.math.isFinite(x));
    }
}
