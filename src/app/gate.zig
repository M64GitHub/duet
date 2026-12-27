//! THE GATE (XXXV.4, FLOW) — an edit of a slot under a playing song, and the
//! device stays open.
//!
//! The slots are fixed arrays and a song's memory is freed with the song, so
//! nothing the player holds moves in an edit. What an edit needs is that no
//! callback is inside while a slot is half written: the UI asks (`shut`), the
//! callback renders the buffer it is asked in and says at its end that it is
//! out, the UI writes and lets go (`open`). An edit takes microseconds and a
//! buffer about 10 ms, so the next callback finds the gate open again and
//! nobody hears that there was one. A longer edit: from the last sample down to
//! silence, silence, and one buffer up again.
//!
//! The callback reads one atomic word at its start and writes it at its end. No
//! lock, nothing it waits for. ONE UI thread asks, one callback answers.

const std = @import("std");

pub const State = enum(u8) {
    /// The callback goes in.
    open,
    /// Asked for: the buffer that reads this is the last one.
    closing,
    /// Nobody is in there, and nobody goes in.
    shut,
};

pub const Gate = struct {
    word: std.atomic.Value(State) = .init(.open),
    /// Frames that went out silent because the gate was shut.
    silent: std.atomic.Value(u64) = .init(0),
    /// The callback's own: where the sound stood, and did it stop there?
    last: [2]f32 = .{ 0, 0 },
    was_shut: bool = false,

    /// 3 ms at 48 kHz.
    const DOWN: usize = 144;

    // ------------------------------------------------------- the callback's half

    /// First thing in a callback. `shut` = stay out of the Engine and hand the
    /// buffer to `quiet`. The answer goes to `leave` at the end.
    pub fn enter(self: *Gate) State {
        return self.word.load(.acquire);
    }

    /// Last thing in it. Asked while it was in there, it says so in the next
    /// one: that one read `closing` at its start. An asker who gave up in the
    /// meantime has opened the gate, and then it stays open.
    pub fn leave(self: *Gate, was: State) void {
        if (was == .closing) _ = self.word.cmpxchgStrong(.closing, .shut, .release, .monotonic);
    }

    /// The buffer of a callback that stays out.
    pub fn quiet(self: *Gate, out: []f32) void {
        @memset(out, 0);
        const n = @min(out.len / 2, DOWN);
        for (0..n) |i| {
            const x = 1 - (@as(f32, @floatFromInt(i)) + 1) / @as(f32, @floatFromInt(n));
            out[2 * i] = self.last[0] * x;
            out[2 * i + 1] = self.last[1] * x;
        }
        self.last = .{ 0, 0 };
        self.was_shut = true;
        _ = self.silent.fetchAdd(out.len / 2, .monotonic);
    }

    /// The buffer of one that was in there: the first after a silence comes up.
    pub fn heard(self: *Gate, out: []f32) void {
        const n = out.len / 2;
        if (n == 0) return;
        if (self.was_shut) for (0..n) |i| {
            const x = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(n));
            out[2 * i] *= x;
            out[2 * i + 1] *= x;
        };
        self.was_shut = false;
        self.last = .{ out[2 * n - 2], out[2 * n - 1] };
    }

    // ------------------------------------------------------------- the UI's half

    /// Ask, and wait for the answer. True = no callback is in there until `open`.
    /// False = none answered in the time (a device that died): it is open, and
    /// the caller needs another road.
    pub fn shut(self: *Gate, timeout_ms: u64) bool {
        std.debug.assert(self.word.load(.monotonic) == .open); // an edit in an edit
        self.word.store(.closing, .release);
        const t0 = std.time.milliTimestamp();
        while (true) {
            if (self.word.load(.acquire) == .shut) return true;
            const waited = @abs(std.time.milliTimestamp() - t0);
            if (waited >= timeout_ms) break;
            // Asleep, never spinning: on a busy machine the scheduler lets a
            // thread that burns its time wait, and 80 of 300 answers were seen
            // later than a buffer. Asleep: none, the latest after 1.7 ms.
            std.Thread.sleep(200 * std.time.ns_per_us);
        }
        // the answer may come this very moment
        return self.word.cmpxchgStrong(.closing, .open, .acquire, .acquire) != null;
    }

    pub fn open(self: *Gate) void {
        self.word.store(.open, .release);
    }
};

// ------------------------------------------------------------------- tests

const t = std.testing;

test "XXXV.4: the gate's states, one callback at a time" {
    var g = Gate{};
    // nobody asks: in, and out again
    var s = g.enter();
    try t.expectEqual(State.open, s);
    // asked while it is in there: this one does not answer, the next one does
    g.word.store(.closing, .release);
    g.leave(s);
    try t.expectEqual(State.closing, g.word.load(.monotonic));
    s = g.enter();
    try t.expectEqual(State.closing, s); // ... and it renders its buffer
    g.leave(s);
    try t.expectEqual(State.shut, g.word.load(.monotonic));
    s = g.enter();
    try t.expectEqual(State.shut, s); // from here on it stays out
    g.leave(s);
    try t.expectEqual(State.shut, g.word.load(.monotonic));
    g.open();
    try t.expectEqual(State.open, g.enter());
    // the asker gave up while the callback was in there: open it stays
    g.word.store(.closing, .release);
    s = g.enter();
    g.open();
    g.leave(s);
    try t.expectEqual(State.open, g.word.load(.monotonic));
}

test "XXXV.4: a callback that never answers, and one that does in the last moment" {
    var g = Gate{};
    try t.expect(!g.shut(3));
    try t.expectEqual(State.open, g.enter());
    try t.expect(!g.shut(0)); // nobody there, no time
    try t.expectEqual(State.open, g.enter());
}

test "XXXV.4: a silence comes down from the last sample and up over a buffer" {
    var g = Gate{};
    var b: [512 * 2]f32 = @splat(0.5);
    g.heard(&b);
    try t.expectEqual(@as(f32, 0.5), b[0]); // nothing was shut: not touched
    g.quiet(&b);
    try t.expectApproxEqAbs(@as(f32, 0.5), b[0], 0.01);
    try t.expectEqual(@as(f32, 0), b[2 * Gate.DOWN - 1]);
    for (2..b.len) |i| try t.expect(b[i] <= b[i - 2]);
    g.quiet(&b);
    for (b) |x| try t.expectEqual(@as(f32, 0), x);
    try t.expectEqual(@as(u64, 1024), g.silent.load(.monotonic));
    b = @splat(0.5);
    g.heard(&b);
    try t.expect(b[0] < 0.001 and b[b.len - 1] > 0.499);
    b = @splat(0.5);
    g.heard(&b);
    try t.expectEqual(@as(f32, 0.5), b[0]);
}

test "XXXV.4: a thread that plays the callback never sees half an edit" {
    const Doc = struct {
        g: Gate = .{},
        a: u64 = 0,
        b: u64 = 0,
        stop: std.atomic.Value(bool) = .init(false),
        torn: u32 = 0,
        ran: u32 = 0,

        fn play(d: *@This()) void {
            while (!d.stop.load(.acquire)) {
                const s = d.g.enter();
                if (s != .shut) {
                    const x = @as(*volatile u64, &d.a).*;
                    std.Thread.yield() catch {};
                    d.torn += @intFromBool(x != @as(*volatile u64, &d.b).*);
                    d.ran += 1;
                }
                d.g.leave(s);
                std.Thread.sleep(20 * std.time.ns_per_us);
            }
        }
    };
    var d = Doc{};
    const th = try std.Thread.spawn(.{}, Doc.play, .{&d});
    var edits: u32 = 0;
    for (0..300) |_| {
        if (!d.g.shut(5_000)) continue;
        @as(*volatile u64, &d.a).* += 1;
        std.Thread.yield() catch {};
        @as(*volatile u64, &d.b).* += 1;
        d.g.open();
        edits += 1;
    }
    d.stop.store(true, .release);
    th.join();
    try t.expectEqual(@as(u32, 300), edits);
    try t.expectEqual(@as(u32, 0), d.torn);
    try t.expect(d.ran > 0);
}
