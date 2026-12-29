//! TIGHT (XXXV.3b) through the real Engine: the project's switch, the
//! player's lookahead, the hybrid's early road and the co-play's pre-roll.
//!
//! A deck renders one tracker tick a call (960 frames at tempo 125 and
//! 48 kHz) and keeps every register write of the SD columns with its tick,
//! and the event ring. The chips themselves stand still: what they get is
//! the subject, and 200 random songs would take a minute to sound.

const std = @import("std");
const graph = @import("graph.zig");
const song_mod = @import("song.zig");
const events = @import("events.zig");
const itf = @import("it/format.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const swhy = @import("sid/swhybrid.zig");
const swplayer = @import("sid/swplayer.zig");
const sidrig = @import("sid/rig.zig");
const Song = song_mod.Song;
const Engine = graph.Engine;
const t = std.testing;

const TICK = 960;
const SD = sidrig.SD_BASE; // chip 1's three columns

const Rec = struct { tick: u32, addr: u8, val: u8 };

const Deck = struct {
    gpa: std.mem.Allocator,
    eng: *Engine,
    tick: u32 = 0,
    recs: std.ArrayList(Rec) = .{},
    evs: std.ArrayList(events.Event) = .{},
    ev_ticks: std.ArrayList(u32) = .{}, // the tick each came out of

    fn write(ctx: *anyopaque, addr: u8, val: u8) void {
        const self: *Deck = @ptrCast(@alignCast(ctx));
        self.recs.append(self.gpa, .{ .tick = self.tick, .addr = addr, .val = val }) catch @panic("oom");
    }

    /// A stopped deck over `doc`; `go` starts it.
    fn init(self: *Deck, gpa: std.mem.Allocator, doc: *Song, timing: sidrig.Timing, loop: graph.Loop) !void {
        doc.rig.timing = timing;
        self.* = .{ .gpa = gpa, .eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = loop, .send_fx = false }) };
        self.eng.sid.enabled.store(false, .release);
        for (self.eng.live.chips) |*c| {
            c.hybrid.write_fn = write;
            c.hybrid.write_ctx = self;
        }
    }
    fn deinit(self: *Deck) void {
        self.recs.deinit(self.gpa);
        self.evs.deinit(self.gpa);
        self.ev_ticks.deinit(self.gpa);
        self.eng.destroy();
    }
    fn step(self: *Deck) !void {
        var buf: [TICK * 2]f32 = undefined;
        self.eng.render(&buf);
        while (self.eng.events.pop()) |ev| {
            try self.evs.append(self.gpa, ev);
            try self.ev_ticks.append(self.gpa, self.tick);
        }
        self.tick += 1;
    }
    fn go(self: *Deck, ticks: u32) !void {
        self.eng.start();
        for (0..ticks) |_| try self.step();
    }
    fn hybrid(self: *Deck) *swhy.HybridSid {
        return &self.eng.live.chips[0].hybrid;
    }
    /// The ticks in which `voice` got `val` as its attack and decay: its
    /// note starts, when no other instrument and no restart writes it.
    fn starts(self: *const Deck, out: *std.ArrayList(u32), voice: u8, val: u8) !void {
        out.clearRetainingCapacity();
        for (self.recs.items) |r| if (r.addr == voice * 7 + 5 and r.val == val) try out.append(self.gpa, r.tick);
    }
};

fn turn(eng: *Engine, timing: sidrig.Timing) void {
    var r = eng.song.rig;
    r.timing = timing;
    eng.publishRig(&r);
}

// the pool: 1..3 are silent at first (and 2 a filter program besides), 4
// sounds in its first tick. Own ADs that nothing else writes.
const DRUM = 1; // restart on the first tick's bit, a filter program
const ARP = 2;
const BRASS = 3; // ... on the second tick's
const TONE = 4;
const AD = [_]u8{ 0x71, 0x72, 0x73, 0x74 };

fn loadInst(gpa: std.mem.Allocator, name: []const u8) !swinst.SwInstrument {
    const bytes = try std.fs.cwd().readFileAlloc(gpa, name, 4096);
    defer gpa.free(bytes);
    return swinst.parseSwiFile(bytes);
}

const Put = struct { row: u16, v: u8 = 0, note: u8 = 0, ins: u8 = 0, fx: u8 = 0, val: u8 = 0, pat: u8 = 0 };
/// A cell of the first IT column: a flow command.
const Flow = struct { row: u16, fx: u8, val: u8, pat: u8 = 0 };
const A = 1;
const B = 2;
const C = 3;
const S = 19;

fn song(gpa: std.mem.Allocator, speed: u8, rows: u16, puts: []const Put, flows: []const Flow) !*Song {
    const m = try itf.Module.createSeeded(gpa, "tight");
    errdefer m.deinit();
    m.speed = speed;
    _ = m.setOrders(&.{ 0, 1, 0xFF });
    try m.materializePattern(1);
    for (0..2) |p| try m.resizePattern(p, rows);
    for (puts) |c| m.patterns[c.pat].cells[@as(usize, c.row) * itf.MAX_CHANNELS + SD + c.v] =
        .{ .note = c.note, .ins = c.ins, .fx = c.fx, .fxparam = c.val };
    for (flows) |c| m.patterns[c.pat].cells[@as(usize, c.row) * itf.MAX_CHANNELS] = .{ .fx = c.fx, .fxparam = c.val };
    const doc = try Song.create(gpa);
    doc.module = m;
    errdefer doc.module = null; // (m's own errdefer frees it)
    errdefer doc.destroy();
    doc.rig.it_channels = 4;
    try doc.rig.setModel(0, .mos8580);
    for ([_][]const u8{ "bass-drum", "arp-major", "brass-synth", "brass-synth" }, 0..) |name, i| {
        var pb: [64]u8 = undefined;
        doc.swi_pool.insts[i] = try loadInst(gpa, try std.fmt.bufPrint(&pb, "tests/corpus/sid-wizard/{s}.swi", .{name}));
        doc.swi_pool.insts[i].data[swinst.OFF_AD] = AD[i];
    }
    doc.swi_pool.insts[TONE - 1].data[swinst.OFF_FRAME1_WF] = 0x11;
    return doc;
}

/// `a` from tick `from_a` on is `b` from tick `from_b` on, write for write.
fn expectShifted(a: []const Rec, from_a: u32, b: []const Rec, from_b: u32) !void {
    var i: usize = 0;
    while (i < a.len and a[i].tick < from_a) i += 1;
    var k: usize = 0;
    while (k < b.len and b[k].tick < from_b) k += 1;
    const n = @min(a.len - i, b.len - k);
    try t.expect(n > 500); // a stream, not a handful
    for (a[i..][0..n], b[k..][0..n]) |x, y| {
        if (x.tick - from_a != y.tick - from_b or x.addr != y.addr or x.val != y.val) {
            std.debug.print("tick {d}: {x:0>2}={x:0>2}, the other at {d}: {x:0>2}={x:0>2}\n", .{ x.tick, x.addr, x.val, y.tick, y.addr, y.val });
            return error.NotTheSameWrites;
        }
    }
}

fn expectSameRing(a: *const Deck, b: *const Deck) !void {
    try t.expectEqual(a.evs.items.len, b.evs.items.len);
    for (a.evs.items, b.evs.items) |x, y| try t.expectEqualDeep(x, y);
}

/// The same song on two decks, EXACT and TIGHT.
fn both(gpa: std.mem.Allocator, doc: *Song, loop: graph.Loop, ticks: u32, exact: *Deck, tight: *Deck) !void {
    try exact.init(gpa, doc, .exact, loop);
    errdefer exact.deinit();
    try exact.go(ticks);
    try tight.init(gpa, doc, .tight, loop);
    errdefer tight.deinit();
    try tight.go(ticks);
}

test "TIGHT: an early note's calls are the late one's, one tick sooner - speeds 3 to 8, over a pattern's end, a jump, a loop, a speed change" {
    const gpa = t.allocator;
    for (3..9) |speed| {
        // three voices, notes on neighbouring rows, on a pattern's first and
        // last row, on the rows a jump, a break and a loop come back to, and
        // behind every speed change; one without a number of its own
        const doc = try song(gpa, @intCast(speed), 16, &.{
            .{ .row = 1, .v = 0, .note = 49, .ins = DRUM },
            .{ .row = 1, .v = 1, .note = 61, .ins = ARP },
            .{ .row = 1, .v = 2, .note = 56, .ins = BRASS },
            .{ .row = 2, .v = 0, .note = 51, .ins = DRUM },
            .{ .row = 3, .v = 0, .note = 54 },
            .{ .row = 5, .v = 1, .note = 63, .ins = ARP, .fx = 0x05, .val = 0x33 },
            .{ .row = 6, .v = 2, .note = 58, .ins = BRASS, .fx = 0x45 },
            .{ .row = 9, .v = 1, .note = 66, .ins = BRASS },
            .{ .row = 10, .v = 0, .note = 49, .ins = ARP },
            .{ .row = 15, .v = 2, .note = 61, .ins = DRUM },
            .{ .pat = 1, .row = 0, .v = 0, .note = 53, .ins = DRUM },
            .{ .pat = 1, .row = 4, .v = 1, .note = 60, .ins = ARP },
            .{ .pat = 1, .row = 8, .v = 2, .note = 48, .ins = BRASS },
            .{ .pat = 1, .row = 9, .v = 0, .note = 48, .ins = DRUM },
        }, &.{
            .{ .row = 4, .fx = S, .val = 0xB0 },
            .{ .row = 7, .fx = S, .val = 0xB1 }, // rows 4 to 7 twice
            .{ .row = 8, .fx = A, .val = 3 },
            .{ .row = 9, .fx = A, .val = 7 },
            .{ .row = 12, .fx = S, .val = 0xE2 }, // three times
            .{ .row = 14, .fx = A, .val = @intCast(speed) },
            .{ .pat = 1, .row = 5, .fx = C, .val = 8 }, // the first pattern's row 8
            .{ .pat = 1, .row = 2, .fx = S, .val = 0x62 }, // two ticks more
        });
        defer doc.destroy();
        var exact: Deck = undefined;
        var tight: Deck = undefined;
        try both(gpa, doc, .forever, 700, &exact, &tight);
        defer exact.deinit();
        defer tight.deinit();
        // (from the first start on: a voice that never had an instrument
        // writes its waveform on every row, wherever its notes start)
        const first: u32 = @intCast(speed);
        try expectShifted(tight.recs.items, first - 1, exact.recs.items, first);
        try expectSameRing(&tight, &exact);
        // ... and the note flash is on the row as well
        for (tight.hybrid().note_trig, exact.hybrid().note_trig) |x, y| try t.expectEqual(x.raw, y.raw);
        try t.expect(exact.hybrid().note_trig[0].raw > 5);
    }
}

test "TIGHT at speed 2: fetched and restarted in one tick, the calls of speed 1" {
    const gpa = t.allocator;
    var one: [9]Put = undefined;
    var two = [_]Put{
        .{ .row = 1, .v = 0, .note = 49, .ins = DRUM },
        .{ .row = 1, .v = 1, .note = 61, .ins = ARP },
        .{ .row = 1, .v = 2, .note = 56, .ins = BRASS },
        .{ .row = 2, .v = 0, .note = 51, .ins = DRUM },
        .{ .row = 3, .v = 0, .note = 54 },
        .{ .row = 6, .v = 1, .note = 63, .ins = ARP },
        .{ .row = 9, .v = 2, .note = 58, .ins = BRASS },
        .{ .row = 10, .v = 0, .note = 63, .ins = ARP },
        .{ .row = 14, .v = 0, .note = 60, .ins = DRUM },
    };
    for (&one, two) |*o, p| {
        o.* = p;
        o.row *= 2;
    }
    const slow = try song(gpa, 2, 32, &two, &.{});
    defer slow.destroy();
    const fast = try song(gpa, 1, 64, &one, &.{});
    defer fast.destroy();
    var tight: Deck = undefined;
    try tight.init(gpa, slow, .tight, .forever);
    defer tight.deinit();
    try tight.go(200);
    var exact: Deck = undefined;
    try exact.init(gpa, fast, .exact, .forever);
    defer exact.deinit();
    try exact.go(200);
    try expectShifted(tight.recs.items, 1, exact.recs.items, 2);
}

test "TIGHT at speed 1: nothing moves" {
    const gpa = t.allocator;
    const doc = try song(gpa, 1, 16, &.{
        .{ .row = 1, .v = 0, .note = 49, .ins = DRUM },
        .{ .row = 2, .v = 0, .note = 51, .ins = DRUM },
        .{ .row = 4, .v = 1, .note = 61, .ins = ARP },
        .{ .row = 5, .v = 2, .note = 56, .ins = BRASS, .fx = S, .val = 0xD1 },
        .{ .row = 9, .v = 0, .note = 54 },
        .{ .row = 15, .v = 1, .note = 60, .ins = TONE },
    }, &.{.{ .row = 11, .fx = S, .val = 0xE3 }});
    defer doc.destroy();
    var exact: Deck = undefined;
    var tight: Deck = undefined;
    try both(gpa, doc, .forever, 120, &exact, &tight);
    defer exact.deinit();
    defer tight.deinit();
    try expectShifted(tight.recs.items, 0, exact.recs.items, 0);
    try expectSameRing(&tight, &exact);
}

test "TIGHT: a glide, a legato, a gate-off, a cut and an effect alone stay on the row, right behind an early note" {
    const gpa = t.allocator;
    const Kind = struct { put: Put, addr: u8, val: ?u8 = null };
    for ([_]Kind{
        .{ .put = .{ .row = 3, .note = 61, .fx = 0x03, .val = 0x20 }, .addr = 4 },
        .{ .put = .{ .row = 3, .note = 61, .ins = 0x3F }, .addr = 4 },
        .{ .put = .{ .row = 3, .note = itf.NOTE_OFF }, .addr = 4 },
        .{ .put = .{ .row = 3, .note = itf.NOTE_CUT }, .addr = 4 },
        .{ .put = .{ .row = 3, .fx = 0x05, .val = 0x5A }, .addr = 5, .val = 0x5A },
        .{ .put = .{ .row = 3, .note = 61, .ins = TONE }, .addr = 5, .val = AD[TONE - 1] },
    }) |k| {
        const doc = try song(gpa, 6, 16, &.{ .{ .row = 2, .note = 49, .ins = ARP }, k.put }, &.{});
        defer doc.destroy();
        var exact: Deck = undefined;
        var tight: Deck = undefined;
        try exact.init(gpa, doc, .exact, .forever);
        defer exact.deinit();
        try tight.init(gpa, doc, .tight, .forever);
        defer tight.deinit();
        for ([_]*Deck{ &exact, &tight }) |d| {
            d.eng.start();
            var before: swhy.HybridSid = undefined;
            for (0..19) |i| {
                if (i == 18) before = d.hybrid().*;
                try d.step();
            }
            // row 3 is tick 18, and that is where the cell does its work
            const v = &d.hybrid().chip.voices[0];
            const was = &before.chip.voices[0];
            if (k.val) |val| {
                var at: std.ArrayList(u32) = .{};
                defer at.deinit(gpa);
                try d.starts(&at, 0, val);
                try t.expectEqualSlices(u32, &.{18}, at.items);
            } else if (k.put.note <= 120) {
                try t.expect(v.dpitch != was.dpitch);
                try t.expectEqual(@as(u8, 0x83), v.slidevib);
            } else {
                try t.expect(v.ptn_gate != was.ptn_gate or v.wft_pos != was.wft_pos);
                try t.expect(k.put.note != itf.NOTE_CUT or (was.ptn_gate == 0xFF and v.ptn_gate == 0xFE));
            }
        }
        try expectSameRing(&tight, &exact);
    }
    // a note slide that is pending when the note comes: the tone glides
    const doc = try song(gpa, 6, 16, &.{ .{ .row = 2, .note = 49, .ins = ARP }, .{ .row = 3, .note = 61, .ins = ARP } }, &.{});
    defer doc.destroy();
    var d: Deck = undefined;
    try d.init(gpa, doc, .tight, .forever);
    defer d.deinit();
    try d.go(15);
    d.hybrid().chip.voices[0].slidevib = 0xFF;
    const pitch = d.hybrid().chip.voices[0].dpitch;
    for (0..3) |_| try d.step();
    try t.expectEqual(pitch, d.hybrid().chip.voices[0].dpitch);
    try d.step(); // tick 18
    try t.expect(pitch != d.hybrid().chip.voices[0].dpitch);
    try t.expectEqual(@as(u8, 0x83), d.hybrid().chip.voices[0].slidevib);
}

test "TIGHT: SDx sounds x ticks after the row, so it starts at x - 1; one that never plays still does not" {
    const gpa = t.allocator;
    const at = struct {
        fn f(g: std.mem.Allocator, speed: u8, x: u8) !*Song {
            const fx: u8 = if (x > 0) S else 0;
            const val: u8 = if (x > 0) 0xD0 | x else 0;
            return song(g, speed, 16, &.{
                .{ .row = 2, .note = 49, .ins = ARP, .fx = fx, .val = val },
                .{ .row = 5, .v = 1, .note = 61, .ins = DRUM, .fx = fx, .val = val },
                .{ .row = 9, .note = 54, .ins = BRASS, .fx = fx, .val = val },
            }, &.{});
        }
    }.f;
    for (1..4) |x| {
        const doc = try at(gpa, 6, @intCast(x));
        defer doc.destroy();
        const less = try at(gpa, 6, @intCast(x - 1));
        defer less.destroy();
        var exact: Deck = undefined;
        var tight: Deck = undefined;
        try both(gpa, doc, .forever, 250, &exact, &tight);
        defer exact.deinit();
        defer tight.deinit();
        try expectSameRing(&tight, &exact); // the ring: x ticks in, on or off
        var sooner: Deck = undefined;
        try sooner.init(gpa, less, .exact, .forever);
        defer sooner.deinit();
        try sooner.go(250);
        try expectShifted(tight.recs.items, 0, sooner.recs.items, 0);
        var got: std.ArrayList(u32) = .{};
        defer got.deinit(gpa);
        try tight.starts(&got, 0, AD[ARP - 1]);
        try t.expectEqual(@as(u32, @intCast(2 * 6 + x - 1)), got.items[0]);
    }
    // as long as its row, or longer: the next row takes it, as ever
    for ([_][2]u8{ .{ 3, 3 }, .{ 3, 4 }, .{ 2, 2 }, .{ 2, 3 }, .{ 1, 1 } }) |c| {
        const doc = try at(gpa, c[0], c[1]);
        defer doc.destroy();
        var exact: Deck = undefined;
        var tight: Deck = undefined;
        try both(gpa, doc, .forever, 100, &exact, &tight);
        defer exact.deinit();
        defer tight.deinit();
        try expectShifted(tight.recs.items, 0, exact.recs.items, 0);
        try expectSameRing(&tight, &exact);
    }
}

test "TIGHT at speed 3: a note that sounds on its row keeps its tick, the next one restarts in one" {
    const gpa = t.allocator;
    const doc = try song(gpa, 3, 16, &.{
        .{ .row = 2, .note = 49, .ins = TONE },
        .{ .row = 3, .note = 61, .ins = DRUM },
    }, &.{});
    defer doc.destroy();
    doc.swi_pool.insts[DRUM - 1].data[swinst.OFF_HR_AD] = 0x0E; // (the others': $0F)
    var d: Deck = undefined;
    try d.init(gpa, doc, .tight, .forever);
    defer d.deinit();
    try d.go(12);
    var at: std.ArrayList(u32) = .{};
    defer at.deinit(gpa);
    try d.starts(&at, 0, AD[TONE - 1]);
    try t.expectEqualSlices(u32, &.{6}, at.items);
    try d.starts(&at, 0, 0x0E);
    try t.expectEqualSlices(u32, &.{7}, at.items);
    try d.starts(&at, 0, AD[DRUM - 1]);
    try t.expectEqualSlices(u32, &.{8}, at.items);
}

test "TIGHT: nothing behind the end starts - a bounced block with and without a tail, a song that ends" {
    const gpa = t.allocator;
    const doc = try song(gpa, 6, 16, &.{
        .{ .row = 0, .note = 49, .ins = ARP },
        .{ .row = 4, .note = 51, .ins = ARP },
        .{ .row = 4, .v = 1, .note = 51, .ins = DRUM },
        .{ .row = 6, .note = 54, .ins = ARP },
        .{ .row = 7, .v = 2, .note = 54, .ins = BRASS, .fx = S, .val = 0xD2 },
        .{ .row = 8, .note = 56, .ins = ARP },
        .{ .row = 8, .v = 1, .note = 56, .ins = DRUM },
        .{ .pat = 1, .row = 15, .v = 0, .note = 56, .ins = ARP },
    }, &.{});
    defer doc.destroy();
    var at: std.ArrayList(u32) = .{};
    defer at.deinit(gpa);
    for ([_]u64{ 0, 5 * TICK }) |tail| {
        var decks: [2]Deck = undefined;
        for (&decks, [_]sidrig.Timing{ .exact, .tight }) |*d, timing| {
            try d.init(gpa, doc, timing, .once);
            d.eng.setScope(.{ .pattern = 0, .row0 = 4, .row1 = 7, .tail_frames = tail });
            try d.go(40);
        }
        defer for (&decks) |*d| d.deinit();
        try expectSameRing(&decks[1], &decks[0]);
        for (&decks, 0..) |*d, on| {
            try t.expect(d.eng.ended());
            // the block's first row has nothing before it: on the row.
            // Row 6 is tick 12; row 8 would be 24 and never comes
            try d.starts(&at, 0, AD[ARP - 1]);
            try t.expectEqualSlices(u32, &.{ 0, 12 - @as(u32, @intCast(on)) }, at.items);
            try d.starts(&at, 1, AD[DRUM - 1]);
            try t.expectEqualSlices(u32, &.{0}, at.items);
            var offs: usize = 0;
            for (d.evs.items) |ev| if (ev.kind == .note_off) {
                offs += 1;
            };
            try t.expectEqual(@as(usize, if (tail > 0) 3 else 0), offs); // the tail's ===
        }
    }
    // the whole song once: its first row does not start again at the end
    var exact: Deck = undefined;
    var tight: Deck = undefined;
    try both(gpa, doc, .once, 2 * 16 * 6 + 4, &exact, &tight);
    defer exact.deinit();
    defer tight.deinit();
    try t.expect(tight.eng.ended());
    try expectSameRing(&tight, &exact);
    try tight.starts(&at, 0, AD[ARP - 1]);
    try t.expectEqualSlices(u32, &.{ 0, 23, 35, 47, 31 * 6 - 1 }, at.items);
    // ... and a song that goes round has its first row early from then on
    var round: Deck = undefined;
    try round.init(gpa, doc, .tight, .forever);
    defer round.deinit();
    try round.go(2 * 16 * 6 + 2);
    try round.starts(&at, 0, AD[ARP - 1]);
    try t.expectEqual(@as(u32, 2 * 16 * 6 - 1), at.items[at.items.len - 1]);
}

test "TIGHT: stop at any tick and go on - every note is there, told once and on its row" {
    const gpa = t.allocator;
    const doc = try song(gpa, 6, 16, &.{
        .{ .row = 2, .note = 49, .ins = ARP },
        .{ .row = 2, .v = 1, .note = 49, .ins = DRUM, .fx = S, .val = 0xD3 },
        .{ .row = 2, .v = 2, .note = 49, .ins = TONE },
    }, &.{});
    defer doc.destroy();
    for (1..20) |stop| {
        var decks: [2]Deck = undefined;
        for (&decks, [_]sidrig.Timing{ .exact, .tight }) |*d, timing| {
            try d.init(gpa, doc, timing, .forever);
            try d.go(@intCast(stop));
            d.eng.stop();
            for (0..3) |_| try d.step();
            d.eng.playOn();
            for (0..20) |_| try d.step();
        }
        defer for (&decks) |*d| d.deinit();
        try expectSameRing(&decks[1], &decks[0]);
        // whatever the chips had when they were silenced, a note whose own
        // tick is behind the stop starts behind it
        var at: std.ArrayList(u32) = .{};
        defer at.deinit(gpa);
        for ([_]u32{ 12, 15, 12 }, [_]u8{ ARP, DRUM, TONE }, 0..) |own, ins, v| {
            try decks[1].starts(&at, @intCast(v), AD[ins - 1]);
            const last = at.items[at.items.len - 1];
            if (stop <= own) try t.expect(last >= stop) else try t.expectEqual(@as(usize, 1), at.items.len);
        }
    }
    // from the top again it is the first time again
    var d: Deck = undefined;
    try d.init(gpa, doc, .tight, .forever);
    defer d.deinit();
    try d.go(12); // the note of row 2 has started, its row has not come
    d.eng.play();
    const again = d.tick;
    for (0..13) |_| try d.step();
    var at: std.ArrayList(u32) = .{};
    defer at.deinit(gpa);
    try d.starts(&at, 0, AD[ARP - 1]);
    try t.expectEqualSlices(u32, &.{ 11, again + 11 }, at.items);
}

test "TIGHT: a cell edited in the tick between a note's start and its row plays as it stands" {
    const gpa = t.allocator;
    const doc = try song(gpa, 6, 16, &.{.{ .row = 2, .note = 49, .ins = ARP }}, &.{});
    defer doc.destroy();
    const cell = &doc.module.?.patterns[0].cells[2 * itf.MAX_CHANNELS + SD];
    var at: std.ArrayList(u32) = .{};
    defer at.deinit(gpa);
    for ([_]u32{ 10, 11, 12 }) |when| {
        cell.* = .{ .note = 49, .ins = ARP };
        var d: Deck = undefined;
        try d.init(gpa, doc, .tight, .forever);
        defer d.deinit();
        try d.go(when);
        cell.* = .{ .note = 61, .ins = TONE };
        for (0..6) |_| try d.step();
        try d.starts(&at, 0, AD[TONE - 1]);
        try t.expectEqualSlices(u32, &.{12}, at.items);
        var notes: usize = 0;
        for (d.evs.items) |ev| if (ev.kind == .note_on) {
            try t.expectEqual(@as(u8, 61), ev.a);
            notes += 1;
        };
        try t.expectEqual(@as(usize, 1), notes);
    }
}

test "TIGHT: turned on and off 200 times at random, every note of the song starts once and is told on its row" {
    const gpa = t.allocator;
    var prng = std.Random.DefaultPrng.init(0x7164);
    const r = prng.random();
    var early: usize = 0;
    for (0..200) |_| {
        var puts: [40]Put = undefined;
        for (&puts) |*p| {
            p.* = .{ .pat = r.uintLessThan(u8, 2), .row = r.uintLessThan(u16, 16), .v = r.uintLessThan(u8, 3) };
            switch (r.uintLessThan(u8, 12)) {
                0 => p.note = itf.NOTE_OFF,
                1 => p.fx = 0x0D, // an effect alone
                2 => p.* = .{ .pat = p.pat, .row = p.row, .v = p.v, .note = 61, .fx = 0x03, .val = 0x20 },
                3 => p.ins = r.intRangeAtMost(u8, 1, 4), // a number alone
                4, 5, 6 => {
                    p.note = r.intRangeAtMost(u8, 40, 70);
                    p.ins = r.intRangeAtMost(u8, 0, 4);
                    p.fx = S;
                    p.val = 0xD0 | r.uintLessThan(u8, 5);
                },
                else => {
                    p.note = r.intRangeAtMost(u8, 40, 70);
                    p.ins = r.intRangeAtMost(u8, 0, 4);
                },
            }
        }
        var flows: [6]Flow = undefined;
        for (&flows) |*f| {
            f.* = .{ .pat = r.uintLessThan(u8, 2), .row = r.uintLessThan(u16, 16), .fx = A, .val = r.intRangeAtMost(u8, 1, 7) };
            if (r.uintLessThan(u8, 3) == 0) {
                f.fx = S;
                f.val = @as(u8, if (r.boolean()) 0x60 else 0xE0) | r.intRangeAtMost(u8, 1, 2);
            }
        }
        const doc = try song(gpa, r.intRangeAtMost(u8, 1, 6), 16, &puts, &flows);
        defer doc.destroy();
        var exact: Deck = undefined;
        try exact.init(gpa, doc, .exact, .forever);
        defer exact.deinit();
        try exact.go(200);
        var d: Deck = undefined;
        try d.init(gpa, doc, .exact, .forever);
        defer d.deinit();
        d.eng.start();
        var on = false;
        for (0..200) |_| {
            if (r.uintLessThan(u8, 3) == 0) {
                on = !on;
                turn(d.eng, if (on) .tight else .exact);
            }
            try d.step();
        }
        try expectSameRing(&d, &exact);
        var want: std.ArrayList(u32) = .{};
        defer want.deinit(gpa);
        var got: std.ArrayList(u32) = .{};
        defer got.deinit(gpa);
        for (0..3) |v| for (AD, 1..) |ad, ins| {
            try exact.starts(&want, @intCast(v), ad);
            try d.starts(&got, @intCast(v), ad);
            // (the last tick may have the start of a note behind the end)
            if (got.items.len == want.items.len + 1 and got.items[want.items.len] == 199) _ = got.pop();
            try t.expectEqual(want.items.len, got.items.len);
            for (want.items, got.items) |w, g| {
                try t.expect(g == w or (g + 1 == w and ins != TONE));
                if (g != w) early += 1;
            }
        };
    }
    try t.expect(early > 300); // the switch did something
}

test "TIGHT: a co-play's tune is one tick ahead, call for call, and the ring hears it on the row" {
    const gpa = t.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const State = struct {
        fn same(a: *const swplayer.SwPlayer, b: *const swplayer.SwPlayer) !void {
            try t.expectEqual(a.call_no, b.call_no);
            try t.expect(std.meta.eql(a.tracks, b.tracks));
            try t.expect(std.meta.eql(a.chips[0].voices, b.chips[0].voices));
            try t.expectEqual(a.chips[0].ctf_hi, b.chips[0].ctf_hi);
            try t.expectEqual(a.chips[0].fswitch, b.chips[0].fswitch);
        }
    };
    for ([_]u8{ 1, 2 }) |fspeed| {
        const doc = try song(gpa, 6, 16, &.{}, &.{});
        defer doc.destroy();
        doc.rig = doc.rig.adoptFileChips(1, .mos8580);
        doc.sw_module = try swmod.load(gpa, bytes);
        doc.sw_module.?.header.fspeed = fspeed;
        var decks: [2]Deck = undefined;
        for (&decks, [_]sidrig.Timing{ .exact, .tight }) |*d, timing| try d.init(gpa, doc, timing, .forever);
        defer for (&decks) |*d| d.deinit();
        const exact = &decks[0];
        const tight = &decks[1];
        for (0..2) |time| {
            // the first start, then F5: the ring is empty before both
            for (&decks) |*d| if (time == 0) d.eng.start() else {
                d.evs.clearRetainingCapacity();
                d.eng.play();
            };
            try exact.step(); // one tick more, and they stand on the same call
            for (0..300) |_| {
                try exact.step();
                try tight.step();
                try State.same(tight.eng.sw_player.?, exact.eng.sw_player.?);
            }
            try tight.step();
            try expectSameRing(tight, exact);
            var notes: usize = 0;
            for (tight.evs.items) |ev| if (ev.dialect == .sw and ev.kind == .note_on) {
                notes += 1;
            };
            try t.expect(notes > 20);
        }
        // turned while it plays: from the next start on. Turned while it
        // stands at its start: that start is the next one
        const d = exact;
        turn(d.eng, .tight);
        try d.step();
        try t.expect(!d.eng.coplay.?.ahead);
        d.eng.rewind();
        try d.step();
        try t.expect(d.eng.coplay.?.ahead);
        turn(d.eng, .exact);
        d.eng.playOn();
        try d.step();
        try t.expect(!d.eng.coplay.?.ahead);
        try t.expectEqual(@as(u32, 3 * @as(u32, fspeed) - 1 + fspeed), d.eng.sw_player.?.call_no);
    }
}

test "TIGHT: the phrases F6 loops in a co-play are on the IT half's rows" {
    const gpa = t.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    for ([_]u8{ 1, 2 }) |fspeed| {
        const doc = try song(gpa, 6, 16, &.{}, &.{});
        defer doc.destroy();
        doc.rig = doc.rig.adoptFileChips(1, .mos8580);
        doc.sw_module = try swmod.load(gpa, bytes); // (speed 6, as the song)
        doc.sw_module.?.header.fspeed = fspeed;
        for ([_]sidrig.Timing{ .exact, .tight }) |timing| {
            var d: Deck = undefined;
            try d.init(gpa, doc, timing, .forever);
            defer d.deinit();
            for ([_]u16{ 0, 0, 5 }) |from| { // from the start, again while it plays, and from a row
                d.evs.clearRetainingCapacity();
                d.ev_ticks.clearRetainingCapacity();
                const at = d.tick;
                d.eng.playPattern(0, from);
                d.eng.playSwPatterns(&.{ 1, 2, 3 }, from);
                for (0..40) |_| try d.step();
                var rows: usize = 0;
                for (d.evs.items, d.ev_ticks.items) |ev, tick| if (ev.dialect == .sw and ev.kind == .row and ev.channel == 0) {
                    try t.expectEqual((from + rows) % doc.sw_module.?.patterns[0].rows_data.len, ev.row);
                    try t.expectEqual(rows * 6 + @as(usize, if (timing == .tight) 0 else 2), tick - at);
                    rows += 1;
                };
                try t.expect(rows >= 6);
            }
        }
    }
}

test "TIGHT: a lone SID-Wizard module has no switch, the same samples in both positions" {
    const gpa = t.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const doc = try Song.openSwm(gpa, bytes);
    defer doc.destroy();
    var out: [2][]f32 = undefined;
    for (&out, [_]sidrig.Timing{ .exact, .tight }) |*o, timing| {
        doc.rig.timing = timing;
        const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
        defer eng.destroy();
        eng.start();
        o.* = try gpa.alloc(f32, 24000 * 2);
        eng.render(o.*);
    }
    defer for (out) |o| gpa.free(o);
    try t.expectEqualSlices(f32, out[0], out[1]);
}
