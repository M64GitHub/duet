//! A SWITCHED-OFF SYNTH IS SILENT (XXXV.7), through the real Engine: the cells
//! of a slot that is off count for nothing, whatever stands in them, and what
//! the grid shows plays.
//!
//! The measure is the song without the cells: the same frames, the same events,
//! the same end. The songs are short, for each is rendered many times.

const std = @import("std");
const graph = @import("graph.zig");
const song_mod = @import("song.zig");
const events = @import("events.zig");
const itf = @import("it/format.zig");
const swmod = @import("sid/swmod.zig");
const sidrig = @import("sid/rig.zig");
const Song = song_mod.Song;
const Engine = graph.Engine;
const t = std.testing;

const ROWS = 8;
const SPEED = 3;
const ROW = SPEED * 960; // frames a row, at tempo 125 and 48 kHz

/// What is on: chips, DUST, DUSK.
const On = struct {
    chips: u4 = 0,
    dust: u4 = 0,
    dusk: u8 = 0,
    wide: u8 = 4,
    /// chip 1 on CH04-CH06, the way `--sid-channels 4,5,6` binds it
    low: bool = false,
    /// a SID-Wizard module beside the song
    swm: bool = false,
};

const STATES = [_]On{
    .{}, // nothing on
    .{ .chips = 1 },
    .{ .chips = 2 }, // SID 2 on, SID 1 off
    .{ .dust = 1 },
    .{ .dusk = 1 },
    .{ .dust = 2, .chips = 4 },
    .{ .dusk = 0x80, .dust = 1, .chips = 1 },
    .{ .chips = 1, .low = true, .wide = 3 },
    .{ .low = true, .wide = 3 }, // ... and that chip parked
    .{ .swm = true },
    .{ .swm = true, .dust = 1 },
    .{ .wide = 40 },
    .{ .wide = 45 },
};

/// A beat on CH01, a held loop on CH02, and a note for every slot that is on.
fn song(on: On) !*Song {
    const m = try itf.Module.createSeeded(t.allocator, "parked");
    const doc = blk: {
        errdefer m.deinit();
        break :blk try Song.create(t.allocator);
    };
    errdefer doc.destroy();
    doc.module = m;
    m.speed = SPEED;
    try m.resizePattern(0, ROWS);
    _ = m.setOrders(&.{ 0, 0xFF });
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 20) % 2 == 0) 9000 else -9000;
    _ = try m.appendSample("beat", "", 8363, 1, &sq);
    _ = try m.appendSample("held", "", 8363, 1, &sq);
    m.samples[1].flags.loop = true;
    m.samples[1].loop_end = m.samples[1].length;
    for ([_]usize{ 0, 4 }) |row| put(m, row, 0, .{ .note = 61, .ins = 1 });
    put(m, 0, 1, .{ .note = 49, .ins = 2 });

    var r = doc.rig;
    r.it_channels = on.wide;
    if (on.low) r.chips[0].chans = .{ 3, 4, 5 };
    for (&r.chips, 0..) |*c, i| c.model = if (on.chips >> @intCast(i) & 1 != 0) .mos8580 else null;
    for (&r.dust, 0..) |*d, i| d.on = on.dust >> @intCast(i) & 1 != 0;
    for (&r.dusk, 0..) |*d, i| d.on = on.dusk >> @intCast(i) & 1 != 0;
    if (on.swm) {
        doc.sw_module = try swmod.createTemplate(t.allocator, 1);
        r = r.adoptFileChips(1, .mos8580);
    }
    try r.validate();
    doc.setRig(r);
    const driven = r.drivenMask();
    for (0..itf.MAX_CHANNELS) |ch| if (driven >> @intCast(ch) & 1 != 0) {
        put(m, 1, ch, .{ .note = 49, .ins = 1 });
    };
    return doc;
}

fn put(m: *itf.Module, row: usize, ch: usize, c: itf.Cell) void {
    m.patterns[0].cells[row * itf.MAX_CHANNELS + ch] = c;
}

/// A whole song: its frames until it ends, and what the ring told of it.
const Played = struct {
    out: std.ArrayList(f32) = .{},
    evs: std.ArrayList(events.Event) = .{},

    fn deinit(self: *Played) void {
        self.out.deinit(t.allocator);
        self.evs.deinit(t.allocator);
    }
    fn of(doc: *const Song) !Played {
        return render(doc, true);
    }
    /// ... and without the chips' own sound, which takes most of the time: a
    /// cell that is heard is heard among the samples, in the ring or in the length.
    fn dry(doc: *const Song) !Played {
        return render(doc, false);
    }
    fn render(doc: *const Song, chips: bool) !Played {
        var self = Played{};
        errdefer self.deinit();
        const eng = try Engine.create(t.allocator, doc, .{}, .{ .sample_rate = 48000, .loop = .once, .send_fx = false });
        defer eng.destroy();
        if (!chips) {
            eng.sid.enabled.store(false, .release);
            if (eng.dust) |d| d.enabled.store(false, .release);
        }
        eng.start();
        // three times what the song has: a cell that slows it down shows
        while (!eng.ended() and self.out.items.len < 2 * 3 * ROWS * ROW) {
            eng.render(try self.out.addManyAsSlice(t.allocator, 960 * 2));
            while (eng.events.pop()) |ev| try self.evs.append(t.allocator, ev);
        }
        return self;
    }
    fn same(self: *const Played, other: *const Played) bool {
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(self.out.items), std.mem.sliceAsBytes(other.out.items))) return false;
        if (self.evs.items.len != other.evs.items.len) return false;
        for (self.evs.items, other.evs.items) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

const Named = struct { what: []const u8, cell: itf.Cell };
/// One of everything that did something in a parked column.
const CELLS = [_]Named{
    .{ .what = "C-5 01, a sample", .cell = .{ .note = 61, .ins = 1 } },
    .{ .what = "01 20, a SID's slide up, IT's speed", .cell = .{ .fx = 1, .fxparam = 0x20 } },
    .{ .what = "02 01, a slide down, IT's jump", .cell = .{ .fx = 2, .fxparam = 1 } },
    .{ .what = "03 20, a portamento, IT's break", .cell = .{ .fx = 3, .fxparam = 0x20 } },
    .{ .what = "T40, the tempo", .cell = .{ .fx = 20, .fxparam = 0x40 } },
    .{ .what = "V20, the song's volume", .cell = .{ .fx = 22, .fxparam = 0x20 } },
    .{ .what = "SE2, the row again", .cell = .{ .fx = 19, .fxparam = 0xE2 } },
    .{ .what = "SB1 on the last row, a loop", .cell = .{ .fx = 19, .fxparam = 0xB1 } },
    .{ .what = "SD1 with a note", .cell = .{ .note = 61, .ins = 2, .fx = 19, .fxparam = 0xD1 } },
    .{ .what = "a send", .cell = .{ .note = 61, .ins = 1, .fx = 27, .fxparam = 0x7F } },
    .{ .what = "a volume and no more", .cell = .{ .volcmd = .vol, .volparam = 9 } },
};

test "XXXV.7: one cell of a switched-off slot: the song is the song without it, on every home and with anything on" {
    for (STATES) |on| {
        const doc = try song(on);
        defer doc.destroy();
        const m = doc.module.?;
        var plain = try Played.dry(doc);
        defer plain.deinit();
        try t.expect(plain.out.items.len >= 2 * ROWS * ROW); // it is a song, and it sounds
        try t.expect(plain.out.items.len <= 2 * (ROWS * ROW + 960));
        // DUSK2, DUST2, SID 1 and SID 2: each where it is parked
        for ([_]usize{ 41, 49, 52, 55 }) |ch| {
            const parked = doc.rig.silentMask() >> @intCast(ch) & 1 != 0;
            if (!parked) continue;
            for (CELLS) |c| {
                const at = 3 * itf.MAX_CHANNELS + ch;
                m.patterns[0].cells[at] = c.cell;
                defer m.patterns[0].cells[at] = .{};
                var got = try Played.dry(doc);
                defer got.deinit();
                if (!got.same(&plain)) {
                    std.debug.print("{any}: CH{d} says {s}, and is heard\n", .{ on, ch + 1, c.what });
                    return error.AParkedCellIsHeard;
                }
            }
        }
    }
}

test "XXXV.7: every parked column full of anything at all, and the file keeps each byte" {
    var prng = std.Random.DefaultPrng.init(0x3507);
    const rnd = prng.random();
    for (STATES) |on| for (0..3) |_| {
        const doc = try song(on);
        defer doc.destroy();
        const m = doc.module.?;
        var plain = try Played.of(doc);
        defer plain.deinit();
        const parked = doc.rig.silentMask();
        for (m.patterns[0].cells, 0..) |*c, i| if (parked >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0) {
            c.* = .{
                .note = rnd.int(u8),
                .ins = rnd.uintAtMost(u8, 4),
                .volcmd = rnd.enumValue(@TypeOf(c.volcmd)),
                .volparam = rnd.uintAtMost(u8, 9),
                .fx = rnd.uintAtMost(u8, 30),
                .fxparam = rnd.int(u8),
            };
        };
        const was = try t.allocator.dupe(itf.Cell, m.patterns[0].cells);
        defer t.allocator.free(was);
        var got = try Played.of(doc);
        defer got.deinit();
        try t.expect(got.same(&plain));
        for (was, m.patterns[0].cells) |a, b| try t.expectEqual(a, b);
    };
}

test "XXXV.7: what the grid shows plays, and so does what it hides below CH41" {
    // a wide song alone, and one beside a module, whose grid ends at CH52
    const Case = struct { on: On, ch: u8, plays: bool };
    for ([_]Case{
        .{ .on = .{ .wide = 64 }, .ch = 64, .plays = true },
        .{ .on = .{ .wide = 41 }, .ch = 41, .plays = true },
        .{ .on = .{ .wide = 41 }, .ch = 42, .plays = false },
        .{ .on = .{ .wide = 4 }, .ch = 40, .plays = true },
        .{ .on = .{ .wide = 4 }, .ch = 41, .plays = false },
        .{ .on = .{ .wide = 52, .chips = 8 }, .ch = 52, .plays = true },
        .{ .on = .{ .wide = 52, .chips = 8 }, .ch = 53, .plays = false },
        .{ .on = .{ .wide = 44, .dust = 1 }, .ch = 44, .plays = true },
        .{ .on = .{ .wide = 44, .dust = 1 }, .ch = 45, .plays = false },
        .{ .on = .{ .wide = 3, .low = true }, .ch = 5, .plays = true }, // the chip is off: samples
        .{ .on = .{ .wide = 64, .swm = true }, .ch = 60, .plays = true },
        .{ .on = .{ .wide = 52, .swm = true }, .ch = 60, .plays = true },
        .{ .on = .{ .wide = 51, .swm = true }, .ch = 51, .plays = true },
        .{ .on = .{ .wide = 51, .swm = true }, .ch = 60, .plays = false },
        .{ .on = .{ .wide = 20, .swm = true }, .ch = 30, .plays = true },
    }) |c| {
        const doc = try song(c.on);
        defer doc.destroy();
        var plain = try Played.dry(doc);
        defer plain.deinit();
        put(doc.module.?, 3, c.ch - 1, .{ .note = 66, .ins = 1 });
        var got = try Played.dry(doc);
        defer got.deinit();
        if (got.same(&plain) == c.plays) {
            std.debug.print("CH{d} on {any}: plays should be {}\n", .{ c.ch, c.on, c.plays });
            return error.TheWrongColumns;
        }
    }
}

/// A deck that plays on, a row a call.
const Deck = struct {
    doc: *Song,
    eng: *Engine,
    out: std.ArrayList(f32) = .{},

    fn init(doc: *Song) !Deck {
        var self = Deck{ .doc = doc, .eng = try Engine.create(t.allocator, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .send_fx = false }) };
        self.eng.start();
        return self;
    }
    fn deinit(self: *Deck) void {
        self.out.deinit(t.allocator);
        self.eng.destroy();
        self.doc.destroy();
    }
    fn play(self: *Deck, frames: usize) !void {
        self.eng.render(try self.out.addManyAsSlice(t.allocator, frames * 2));
    }
    /// IT CHANNELS from here on, as `publishRigLive` does it.
    fn width(self: *Deck, n: u8) !void {
        var r = self.doc.rig;
        try r.setItChannels(n);
        self.doc.setRig(r);
        self.eng.publishRig(&r);
    }
    fn rows(self: *const Deck, from: usize, to: usize) []const f32 {
        return self.out.items[from * ROW * 2 .. to * ROW * 2];
    }
};

/// A held note on CH45, with a second one behind it that its NNA left ringing,
/// a jump further down, and a note again in the last row.
fn wideSong(with: bool) !*Song {
    const doc = try song(.{ .wide = 64 });
    errdefer doc.destroy();
    const m = doc.module.?;
    for (1..3) |n| _ = try m.appendInstrument("i", @intCast(n));
    for (m.instruments[0..2]) |*i| i.nna = 1; // continue
    m.flags.instruments = true;
    if (with) {
        put(m, 0, 44, .{ .note = 54, .ins = 2 });
        put(m, 1, 44, .{ .note = 58, .ins = 2 });
        put(m, 4, 44, .{ .fx = 3, .fxparam = 0 });
        put(m, 7, 44, .{ .note = 66, .ins = 2 });
    }
    return doc;
}

test "XXXV.7: IT CHANNELS moved while it plays: it counts from the next row, both ways, and what rang there ends soft" {
    var moved = try Deck.init(try wideSong(true));
    defer moved.deinit();
    var stays = try Deck.init(try wideSong(true));
    defer stays.deinit();
    var without = try Deck.init(try wideSong(false));
    defer without.deinit();
    // two rows and a half: both notes ring, one of them in the background
    for ([_]*Deck{ &moved, &stays, &without }) |d| try d.play(2 * ROW + ROW / 2);
    try t.expect(moved.eng.player.?.channels[44].v.active);
    try moved.width(44);
    // the row it is in goes on as it was ...
    for ([_]*Deck{ &moved, &stays, &without }) |d| try d.play(ROW / 2);
    try t.expectEqualSlices(f32, stays.rows(0, 3), moved.rows(0, 3));
    // ... and from the next one on CH45 is not there: after the end of its notes
    // (under a millisecond) it is the song that never had it, the jump in row 4
    // with it
    for ([_]*Deck{ &moved, &without }) |d| try d.play(4 * ROW);
    try t.expect(!moved.eng.player.?.channels[44].v.active);
    for (&moved.eng.player.?.bg) |*v| try t.expect(!v.active or v.host_chan != 44);
    const soft = 2 * 64;
    const a = moved.rows(3, 7);
    const b = without.rows(3, 7);
    try t.expectEqualSlices(f32, b[soft..], a[soft..]);
    // no step at the border: no farther from sample to sample than the notes'
    // own waves went
    var own: f32 = 0;
    for (2..moved.rows(0, 3).len) |i| own = @max(own, @abs(moved.out.items[i] - moved.out.items[i - 2]));
    for (moved.rows(0, 3).len..moved.rows(0, 3).len + soft) |i| try t.expect(@abs(moved.out.items[i] - moved.out.items[i - 2]) <= own);
    // shown again in the middle of row 6: row 7 has its note
    try moved.width(45);
    for ([_]*Deck{ &moved, &without }) |d| try d.play(ROW);
    try t.expect(moved.eng.player.?.channels[44].v.active);
    try t.expect(!std.mem.eql(f32, moved.rows(7, 8), without.rows(7, 8)));
}

test "XXXV.7: a rewind, a rebuild and a stopped song take the border along" {
    var d = try Deck.init(try wideSong(true));
    defer d.deinit();
    try d.width(40);
    d.eng.stop();
    try d.play(ROW);
    d.eng.play();
    try d.play(ROW);
    try t.expect(!d.eng.player.?.channels[44].v.active);
    try t.expect(d.eng.player.?.channels[1].v.active);
    try d.eng.rebuild();
    d.eng.play();
    try d.play(ROW);
    try t.expect(!d.eng.player.?.channels[44].v.active);
    try d.width(64);
    d.eng.play();
    try d.play(ROW);
    try t.expect(d.eng.player.?.channels[44].v.active);
}

test "XXXV.7: the length a host asks for is the song's, with its slots on and off" {
    const doc = try song(.{ .chips = 3 });
    defer doc.destroy();
    put(doc.module.?, 3, 55, .{ .fx = 3, .fxparam = 0x20 });
    put(doc.module.?, 5, 52, .{ .fx = 1, .fxparam = 0x20 });
    for ([_]u4{ 3, 1, 2, 0, 3 }) |chips| {
        var r = doc.rig;
        for (&r.chips, 0..) |*c, i| c.model = if (chips >> @intCast(i) & 1 != 0) .mos8580 else null;
        doc.setRig(r);
        const eng = try Engine.create(t.allocator, doc, .{}, .{ .sample_rate = 48000, .loop = .once, .send_fx = false });
        defer eng.destroy();
        try t.expectEqual(@as(u64, ROWS * ROW), try eng.duration(48000 * 20));
    }
}

test "XXXV.7: MOVE TO under a playing song: a parked column's last number is left alone" {
    var d = try Deck.init(try wideSong(true));
    defer d.deinit();
    try d.play(ROW);
    const p = d.eng.player.?;
    try t.expectEqual(@as(u8, 2), p.channels[44].pending_smp);
    try d.width(44);
    try d.play(ROW);
    p.renumber(.instrument, 1, 0, true);
    try t.expectEqual(@as(u8, 2), p.channels[44].pending_smp);
    try t.expectEqual(@as(u8, 1), p.channels[1].pending_smp); // CH02 played 2, and it is 1 now
    try d.width(45);
    p.renumber(.instrument, 1, 0, true);
    try t.expectEqual(@as(u8, 1), p.channels[44].pending_smp);
}
