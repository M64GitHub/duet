//! What an Engine tells the program around it while it plays, for demos and games that move with
//! the music: a row begins, a note starts, an effect runs, the song loops or ends, one of the
//! song's own markers is reached.
//!
//! A row can begin anywhere inside a buffer, so every event carries the frame it sounds at, in
//! the Engine's own clock (`Engine.frames`). The render thread writes them into a ring, without
//! a lock and without waiting, and one other thread takes them out:
//!
//!   while (engine.events.pop()) |ev| if (ev.kind == .row) flash(ev.frame);
//!
//! When nobody takes them the ring fills up, and new events are dropped and counted
//! (`takeDropped`). Of 185 songs the busiest has 152 events in a sixtieth of a second, so a
//! program that empties the ring once per picture never loses one.

const std = @import("std");

/// How many events the ring holds, 4096 unless the build chose another number (options.zig).
pub const CAP: usize = @import("options.zig").event_ring_cap;

/// The most a song can have.
pub const MAX_MARKERS: usize = 256;
/// A point in the song that makes no sound and carries a number, for whatever a demo wants to do
/// there. Markers are part of a project (.zon), not of the .it. One belongs to a row of a
/// pattern, so it comes each time the pattern plays: the event's `order` tells which time it is.
pub const Marker = extern struct {
    pattern: u8,
    /// the column it is drawn in, counted from 0
    chan: u8,
    row: u16,
    value: u16,
};

/// What happened. The numbers are the C library's, too.
pub const Kind = enum(u8) {
    /// a row begins: the one to synchronize with
    row = 0,
    /// the song moved to another place in its order list
    order = 1,
    /// a pattern loop (`SBx`) jumped back; a = the row it jumps to
    pattern_loop = 2,
    /// the song started over; a = how often it has by now
    song_loop = 3,
    song_end = 4,
    /// a = the note, b = the instrument or patch
    note_on = 5,
    /// the pattern ends a note; a = the byte in its note column (IT: 255 `===`, 254 `^^^`,
    /// 253 `~~~`)
    note_off = 6,
    /// an effect, on the first tick it runs: a = the effect (IT: `A` = 1; a SID voice: SID-Wizard's
    /// number), b = its parameter, `tick` = the delay an `SDx` gave it
    effect = 7,
    /// the volume column: a = its command, b = the value; for DUST and DUSK a = the volume
    volcol = 8,
    /// `channel` = the marker's column, a | b << 8 = its value
    marker = 9,
};

/// The kind of column it comes from.
pub const Dialect = enum(u8) {
    /// samples, as in every IT module
    it = 0,
    /// a voice of a SID chip, inside an IT pattern
    sd = 1,
    /// the DUST synth
    dust = 2,
    /// the DUSK synth
    dusk = 3,
    /// a track of a SID-Wizard module, with its numbers: `channel` = the track, `pattern`
    /// counted from 1, `order` = the place in the track's own order list
    sw = 4,
};

pub const Event = extern struct {
    /// the frame its tick begins at, counted since the Engine was made: play, stop and seek
    /// do not set it back
    frame: u64,
    kind: Kind,
    dialect: Dialect,
    /// the column in the pattern, or the SID-Wizard track, counted from 0
    channel: u8,
    /// the tick of the row, 0 = its first
    tick: u8,
    order: u16,
    pattern: u16,
    row: u16,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    _pad: u8 = 0,
};

comptime {
    // the C header promises it
    std.debug.assert(@sizeOf(Event) == 24);
}

/// One writer, the render thread, and one reader. It must not move while an Engine writes to it.
pub const Ring = struct {
    buf: [CAP]Event = undefined,
    /// moved by the writer; both counters only go up, and wrap
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// moved by the reader
    tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// events that found the ring full
    dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// The render thread's: one event in, or one drop counted.
    pub fn push(self: *Ring, ev: Event) void {
        const h = self.head.load(.monotonic);
        const tl = self.tail.load(.acquire);
        if (h -% tl >= CAP) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            return;
        }
        self.buf[h % CAP] = ev;
        self.head.store(h +% 1, .release);
    }

    /// The reader's: the oldest event still there, or null.
    pub fn pop(self: *Ring) ?Event {
        const tl = self.tail.load(.monotonic);
        const h = self.head.load(.acquire);
        if (h == tl) return null;
        const ev = self.buf[tl % CAP];
        self.tail.store(tl +% 1, .release);
        return ev;
    }

    /// The reader's: how many are waiting.
    pub fn pending(self: *const Ring) u32 {
        return self.head.load(.acquire) -% self.tail.load(.monotonic);
    }

    /// The reader's: forget what is waiting, after a jump for example. The count of dropped
    /// events stays.
    pub fn clear(self: *Ring) void {
        self.tail.store(self.head.load(.acquire), .release);
    }

    /// The reader's: how many were dropped since the last call. If any, there is a hole in what
    /// you heard, and `Engine.position` says where the song is.
    pub fn takeDropped(self: *Ring) u32 {
        return self.dropped.swap(0, .monotonic);
    }
};

// ------------------------------------------------------------- tests

const t = std.testing;

test "event ring: FIFO, capacity, the drop counter, clear" {
    var r = try t.allocator.create(Ring);
    defer t.allocator.destroy(r);
    r.* = .{};
    try t.expect(r.pop() == null);
    try t.expectEqual(@as(u32, 0), r.pending());
    r.push(.{ .frame = 7, .kind = .row, .dialect = .it, .channel = 0, .tick = 0, .order = 1, .pattern = 2, .row = 3 });
    r.push(.{ .frame = 9, .kind = .note_on, .dialect = .dust, .channel = 48, .tick = 0, .order = 1, .pattern = 2, .row = 3, .a = 61, .b = 1 });
    try t.expectEqual(@as(u32, 2), r.pending());
    const first = r.pop().?;
    try t.expectEqual(@as(u64, 7), first.frame);
    try t.expectEqual(Kind.row, first.kind);
    const second = r.pop().?;
    try t.expectEqual(Kind.note_on, second.kind);
    try t.expectEqual(@as(u8, 61), second.a);
    try t.expect(r.pop() == null);
    // CAP events fit, the next one is dropped and counted
    var i: u32 = 0;
    while (i < CAP) : (i += 1)
        r.push(.{ .frame = i, .kind = .row, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = @intCast(i & 0xFFFF) });
    try t.expectEqual(@as(u32, CAP), r.pending());
    r.push(.{ .frame = 99999, .kind = .row, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = 0 });
    try t.expectEqual(@as(u32, 1), r.takeDropped());
    try t.expectEqual(@as(u32, 0), r.takeDropped());
    // the oldest is still there, the newest was dropped
    try t.expectEqual(@as(u64, 0), r.pop().?.frame);
    try t.expectEqual(@as(u64, 1), r.pop().?.frame);
    r.clear();
    try t.expect(r.pop() == null);
    try t.expectEqual(@as(u32, 0), r.pending());
    // after a clear the ring goes on
    r.push(.{ .frame = 5, .kind = .song_end, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = 0 });
    try t.expectEqual(Kind.song_end, r.pop().?.kind);
}
