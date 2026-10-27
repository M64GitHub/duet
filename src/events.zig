//! THE EVENT RING (XXI.d THE HOST SURFACE; DESIGN-LIBDUET § 5.3) —
//! sync for demos and games.
//!
//! A demo needs "row 32 of order 5 started at output frame N", not a
//! poll: `position()` (§ 5.4) is one word per render call, and a row
//! can start anywhere inside a buffer. So the render thread writes an
//! event at every dispatch it makes — a row entry, an order change, a
//! song loop or end, a note-on, an effect at its tick-0 dispatch, a
//! MARKER (the `.zon`'s own sync table, § 5.3) — stamped with the
//! Engine's OUTPUT CLOCK (`Engine.frames` + the offset of the tick's
//! sample inside the buffer: the tick's own boundary, the way DUSK's
//! `trace_pos` reasons), and ONE host thread drains it.
//!
//! THE LAW OF THE RING: a fixed-capacity SPSC ring, written under the
//! audio callback law (no lock, no allocation — a store and two
//! atomics), never blocking. When the host falls behind the ring DROPS
//! the newest event and says so (`dropped` counts; the host reads it
//! beside `pop`). Four thousand events (the default `CAP`) is ~100 KB
//! and a few seconds of the busiest song; a host that drains once per
//! frame never sees a drop — over 185 real songs the busiest 128-frame
//! block holds 130 events and the busiest 60 Hz frame's worth 152
//! (XXIX.B5, the measurement behind a small build's `event_ring_cap`).
//! The `--dust-trace`/`--dusk-trace` roads keep their own
//! attribution streams (offline, synchronous — the oracles); this is
//! the LIVE stream, a change of law and not a refactor.

const std = @import("std");

/// The ring's capacity in events: 4,096 unless the build chooses
/// (`src/options.zig` `event_ring_cap`, XXIX.B5), a power of two.
pub const CAP: usize = @import("options.zig").event_ring_cap;

/// THE MARKERS (m64's s125b ruling, § 5.3): a song can carry INAUDIBLE
/// sync points with a VALUE — *"callbacks for demo sync, or purposes we
/// do not know yet"*. They live in the `.zon` as a table (v12), never in
/// an `.it` cell (measured: no free cell byte is inert in openmpt on a
/// sounding channel — `tools/fxcompat.py`). PATTERN-addressed: a reused
/// pattern fires its markers at every occurrence, and the event's
/// `order` tells the occurrences apart. `chan` is an IT column — where
/// the grid draws and edits them (an OVERLAY at the row, not a cell).
pub const MAX_MARKERS: usize = 256;
pub const Marker = extern struct {
    pattern: u8,
    /// 0-based IT column
    chan: u8,
    row: u16,
    value: u16,
};

/// What happened. `extern` so the C ABI (XXI.e) hands the same bytes
/// across; the enums are one byte each for the same reason.
pub const Kind = enum(u8) {
    /// a row entered — THE SYNC WORKHORSE (order/pattern/row; tick 0)
    row = 0,
    /// the order walk moved to another order-list position
    order = 1,
    /// an `SBx` loop jumped back (a = the target row)
    pattern_loop = 2,
    /// the order list wrapped (its end, or a `---`): `a` = the loop
    /// count so far under `.forever`/`.times`
    song_loop = 3,
    /// the song ended (`.once`/`.times` — the map's verdict, a
    /// scoped bounce's cut, an orderlist that halts)
    song_end = 4,
    /// a note started on `channel` (a = note, b = instrument/patch)
    note_on = 5,
    /// a note ended by a cell (`===` / `^^^` / `~~~`; a = the cell's
    /// note byte)
    note_off = 6,
    /// an effect at its tick-0 dispatch (a = the effect byte the
    /// dialect spells — IT's `A`=1..`Z`=26 and the letters past Z,
    /// the SD dialect's decoded byte, DUST/DUSK's own letters — b =
    /// its parameter; `tick` = the delay an `SDx` put on it)
    effect = 7,
    /// a volume-column command at tick 0 (a = the command, b = value)
    volcol = 8,
    /// a MARKER from the song's table (`Song.markers`): channel = the
    /// marker's column, a|b<<8 = its value
    marker = 9,
};

/// Whose cell it was.
pub const Dialect = enum(u8) {
    /// the IT column (a PCM channel)
    it = 0,
    /// an SD column (the SW-in-IT dialect, a chip voice)
    sd = 1,
    /// a SYN column (DUST)
    dust = 2,
    /// a DUSK column
    dusk = 3,
    /// a SID-Wizard track (a co-played or standalone `.swm`: `channel`
    /// is the TRACK, `pattern` its 1-based phrase, `order` its
    /// orderlist position — the SW numbers)
    sw = 4,
};

pub const Event = extern struct {
    /// ENGINE frames: the output clock at the tick this event belongs
    /// to — monotonic since `create`, never reset by a transport verb.
    frame: u64,
    kind: Kind,
    dialect: Dialect,
    /// the pattern channel (IT/SD/DUST/DUSK: 0-based; SW: the track)
    channel: u8,
    /// the tick inside the row the dispatch ran on (0 = the row's own)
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
    // the C ABI's promise: 24 bytes, naturally aligned
    std.debug.assert(@sizeOf(Event) == 24);
}

/// The ring. Heap-pinned inside the Engine (it never moves — the
/// producer holds a pointer for the life of the graph).
pub const Ring = struct {
    buf: [CAP]Event = undefined,
    /// written by the producer (the render thread), read by both
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// written by the consumer (the host thread), read by both
    tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// events the producer had to drop (the ring was full); the host
    /// reads it beside `pop` — a nonzero value means the stream has a
    /// hole and the host should re-sync from `position()`
    dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// RENDER THREAD: one event in, or one drop counted. Two atomic
    /// loads, one store of 24 bytes, one atomic store — the callback
    /// law holds.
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

    /// HOST THREAD: the oldest event not yet taken, or null.
    pub fn pop(self: *Ring) ?Event {
        const tl = self.tail.load(.monotonic);
        const h = self.head.load(.acquire);
        if (h == tl) return null;
        const ev = self.buf[tl % CAP];
        self.tail.store(tl +% 1, .release);
        return ev;
    }

    /// HOST THREAD: how many events wait.
    pub fn pending(self: *const Ring) u32 {
        return self.head.load(.acquire) -% self.tail.load(.monotonic);
    }

    /// HOST THREAD: forget everything queued (a seek, a song swap — the
    /// old stream's rows are nobody's business now). The drop counter
    /// is the host's to read and reset (`takeDropped`).
    pub fn clear(self: *Ring) void {
        self.tail.store(self.head.load(.acquire), .release);
    }

    /// HOST THREAD: the drop count since the last call, zeroed.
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
    // fill it whole: CAP events fit, the next one is a counted drop
    var i: u32 = 0;
    while (i < CAP) : (i += 1)
        r.push(.{ .frame = i, .kind = .row, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = @intCast(i & 0xFFFF) });
    try t.expectEqual(@as(u32, CAP), r.pending());
    r.push(.{ .frame = 99999, .kind = .row, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = 0 });
    try t.expectEqual(@as(u32, 1), r.takeDropped());
    try t.expectEqual(@as(u32, 0), r.takeDropped());
    // the oldest survives, the newest was the drop; the order holds
    // across the wrap
    try t.expectEqual(@as(u64, 0), r.pop().?.frame);
    try t.expectEqual(@as(u64, 1), r.pop().?.frame);
    r.clear();
    try t.expect(r.pop() == null);
    try t.expectEqual(@as(u32, 0), r.pending());
    // ... and the indices keep counting past the clear
    r.push(.{ .frame = 5, .kind = .song_end, .dialect = .it, .channel = 0, .tick = 0, .order = 0, .pattern = 0, .row = 0 });
    try t.expectEqual(Kind.song_end, r.pop().?.kind);
}
