//! A song rendered to its end: what `duet --render`, the export in the program, its stems and
//! the export of a selection are made with.
//!
//! A `Job` renders in steps, so that a program can draw between them; there is no thread in here.
//! The samples go to a `Sink`, a function of the caller's: this file opens none (the programs'
//! WAV writer is src/app/wavfile.zig).
//!
//! A Job plays a copy of the song on an `Engine` of its own. So the song may be played and edited
//! meanwhile, and the same song always gives the same samples. It is made on the heap and does
//! not move, because its Engine points into it.

const std = @import("std");
const itf = @import("it/format.zig");
const dsp = @import("audio/dsp.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const sidrig = @import("sid/rig.zig");
const graph = @import("graph.zig");
const song_mod = @import("song.zig");

// for a `Spec`: which part of the song
pub const Solo = graph.Solo;
pub const BlockScope = graph.BlockScope;
pub const bounceMasks = graph.bounceMasks;

/// Frames in one step of a Job, 85 ms at 48 kHz.
pub const CHUNK = 4096;

// ------------------------------------------------------------- the job

/// Where the samples go: interleaved stereo, piece by piece in order, the last piece may be short.
/// The Job keeps the pointer, so `ctx` has to stay where it is.
pub const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, samples: []const f32) anyerror!void,
};

var discard_ctx: u8 = 0;
fn discardWrite(_: *anyopaque, _: []const f32) anyerror!void {}
/// Throws them away. The `Stats` still count.
pub const discard: Sink = .{ .ctx = &discard_ctx, .write = discardWrite };

pub const Spec = struct {
    sample_rate: u32,
    sink: Sink = discard,
    /// The longest it may get, in frames: a song that is still going is cut there.
    max_frames: u64,
    /// Fades out over the last frames, wherever the end comes from. 0 = no fade.
    fade_frames: u64 = 0,
    /// A song that ends by itself rings on for this long, and the last quarter second of that
    /// fades to nothing. 0 = none. A `scope` has a tail of its own.
    tail_frames: u64 = 0,
    /// True = a song that ends by itself ends on its very last frame. False = the last step is
    /// kept whole, up to 85 ms more, as `duet --render` has it. With a `scope` or a tail the end
    /// is always exact.
    exact_end: bool = false,

    /// The song. The Job copies its settings at `create` and shares its modules, so it has to
    /// live longer than the Job.
    song: *const song_mod.Song,
    /// The song files alone, without the project's mixer settings and muted SID voices.
    bare: bool = false,
    solo: ?Solo = null,
    /// One block of a pattern. Not together with `solo`.
    scope: ?BlockScope = null,
};

/// What came out, after the fades: `peak` 1.0 is full scale, `clips` counts the samples above it.
pub const Stats = struct {
    frames: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,
    /// The most that the master's compressor and limiter took away, in dB.
    gr_comp_db: f32 = 0,
    gr_lim_db: f32 = 0,
};

pub const Status = union(enum) { running, done: Stats };

pub const Job = struct {
    alloc: std.mem.Allocator,
    spec: Spec,

    /// The Job's copy of the song.
    shadow: *song_mod.Song,
    eng: ?*graph.Engine = null,

    /// The last `fade_frames` of the sound, not yet handed over, as a ring.
    tail: []f32 = &.{},
    tail_fill: usize = 0,
    tail_pos: usize = 0,

    total: u64 = 0, // frames so far, those in the ring too
    peak: f32 = 0,
    clips: u64 = 0,
    /// The peak since the caller last looked and set it back to 0, for a progress bar.
    ui_peak: f32 = 0,
    done: bool = false,
    stats: Stats = .{},

    pub fn create(alloc: std.mem.Allocator, spec: Spec) !*Job {
        const shadow = try song_mod.Song.shadow(alloc, spec.song, spec.bare);
        errdefer shadow.destroy();
        const self = try alloc.create(Job);
        self.* = .{
            .alloc = alloc,
            .spec = spec,
            .shadow = shadow,
        };
        errdefer alloc.destroy(self);
        try self.wireUp();
        return self;
    }

    fn wireUp(self: *Job) !void {
        const spec = &self.spec;
        const doc = self.shadow;
        // Stems have to add up to the mix, and that only holds for what treats each sound alone.
        // So the master's compressor and limiter, the drive and all ducking are off in them.
        // Delay, reverb and chorus stay.
        if (spec.solo != null) {
            doc.room.comp.on = false;
            doc.room.lim.on = false;
            doc.room.fx.drive.on = false;
            doc.room.fx.delay.duck = 0;
            doc.room.fx.reverb.duck = 0;
            doc.room.fx.chorus.duck = 0;
            doc.room.fx.drive.duck = 0;
        }
        const eng = try graph.Engine.create(self.alloc, doc, .{
            .sid_mute = doc.sid_mute,
        }, .{
            .sample_rate = spec.sample_rate,
            .loop = .once,
            .jam = false,
        });
        self.eng = eng;
        eng.start();
        if (spec.tail_frames > 0) eng.setEndTail(spec.tail_frames);
        if (spec.solo) |so| eng.setStemSolo(so);

        if (spec.scope) |sc| eng.setScope(sc);

        if (spec.fade_frames > 0)
            self.tail = try self.alloc.alloc(f32, @intCast(spec.fade_frames * 2));
    }

    /// Renders up to `spans` pieces of `CHUNK` frames. Call it until it says `done`.
    pub fn step(self: *Job, spans: u32) !Status {
        if (self.done) return .{ .done = self.stats };
        const eng = self.eng.?;
        var buf: [CHUNK * 2]f32 = undefined;
        var s: u32 = 0;
        while (s < spans) : (s += 1) {
            if (eng.ended() or self.total >= self.end())
                return .{ .done = try self.finalize() };
            eng.render(buf[0..]);
            const remain = self.end() - self.total;
            var take: usize = @intCast(@min(@as(u64, CHUNK), remain));
            if ((self.spec.scope != null or self.spec.tail_frames > 0 or self.spec.exact_end) and eng.player != null) {
                // No silence behind the last row, or a block could not be looped: only what the
                // player has really mixed.
                const mixed: u64 = eng.framesMixed() - self.total;
                take = @min(take, @as(usize, @intCast(mixed)));
            }
            if (self.tailEnd()) |e| self.fadeTail(buf[0 .. take * 2], e);
            try self.push(buf[0 .. take * 2]);
            self.total += take;
        }
        if (eng.ended() or self.total >= self.end())
            return .{ .done = try self.finalize() };
        return .running;
    }

    /// The frame the tail ends at, once the song has ended by itself. A song that `max_frames`
    /// ends has none.
    fn tailEnd(self: *const Job) ?u64 {
        if (self.spec.tail_frames == 0) return null;
        const from = self.eng.?.tailFrom() orelse return null;
        return if (from < self.spec.max_frames) from + self.spec.tail_frames else null;
    }

    /// Where the file ends at the latest.
    fn end(self: *const Job) u64 {
        return self.tailEnd() orelse self.spec.max_frames;
    }

    /// The last quarter second before `e`, down to nothing: a voice whose instrument never fades
    /// ends without a click as well.
    fn fadeTail(self: *const Job, chunk: []f32, e: u64) void {
        const over = @min(self.spec.sample_rate / 4, self.spec.tail_frames);
        for (0..chunk.len / 2) |i| {
            const left = e - (self.total + i); // with this frame
            if (left > over) continue;
            const g: f32 = if (left == 1) 0 else fadeGain(over - left, over);
            chunk[i * 2] *= g;
            chunk[i * 2 + 1] *= g;
        }
    }

    /// All of it at once.
    pub fn runToEnd(self: *Job) !Stats {
        while (true) {
            switch (try self.step(16)) {
                .running => {},
                .done => |st| return st,
            }
        }
    }

    /// Everything that goes to the sink goes through here, so the `Stats` are the file's.
    fn emit(self: *Job, s: []const f32) !void {
        for (s) |v| {
            const a = @abs(v);
            if (a > self.peak) self.peak = a;
            if (a > self.ui_peak) self.ui_peak = a;
            if (a > 1.0) self.clips += 1;
        }
        try self.spec.sink.write(self.spec.sink.ctx, s);
    }

    /// Through the ring, which keeps the newest `fade_frames` back until `finalize` fades them.
    fn push(self: *Job, samples: []const f32) !void {
        if (self.tail.len == 0) return self.emit(samples);
        var d = samples;
        while (d.len > 0) {
            if (self.tail_fill < self.tail.len) {
                const n: usize = @min(self.tail.len - self.tail_fill, d.len);
                @memcpy(self.tail[self.tail_fill..][0..n], d[0..n]);
                self.tail_fill += n;
                d = d[n..];
            } else {
                const n: usize = @min(self.tail.len - self.tail_pos, d.len);
                try self.emit(self.tail[self.tail_pos..][0..n]);
                @memcpy(self.tail[self.tail_pos..][0..n], d[0..n]);
                self.tail_pos += n;
                if (self.tail_pos == self.tail.len) self.tail_pos = 0;
                d = d[n..];
            }
        }
    }

    fn finalize(self: *Job) !Stats {
        if (self.done) return self.stats;
        if (self.tail.len > 0 and self.tail_fill > 0) {
            // the ring in the order of the sound
            const scratch = try self.alloc.alloc(f32, self.tail_fill);
            defer self.alloc.free(scratch);
            if (self.tail_fill < self.tail.len) {
                @memcpy(scratch, self.tail[0..self.tail_fill]);
            } else {
                const head = self.tail.len - self.tail_pos;
                @memcpy(scratch[0..head], self.tail[self.tail_pos..]);
                @memcpy(scratch[head..], self.tail[0..self.tail_pos]);
            }
            const frames = self.tail_fill / 2;
            for (0..frames) |i| {
                const g = fadeGain(i, frames);
                scratch[i * 2] *= g;
                scratch[i * 2 + 1] *= g;
            }
            try self.emit(scratch);
        }
        const mc = &self.eng.?.master;
        self.stats = .{
            .frames = self.total,
            .peak = self.peak,
            .clips = self.clips,
            .gr_comp_db = @bitCast(mc.gr_pub[0].swap(0, .monotonic)),
            .gr_lim_db = @bitCast(mc.gr_pub[1].swap(0, .monotonic)),
        };
        self.done = true;
        return self.stats;
    }

    pub fn destroy(self: *Job) void {
        if (self.tail.len > 0) self.alloc.free(self.tail);
        if (self.eng) |e| e.destroy();
        self.shadow.destroy(); // after the Engine that reads it
        self.alloc.destroy(self);
    }
};

/// Frame `i` of a fade over `frames`: cos^2, down to nothing at its end.
fn fadeGain(i: u64, frames: u64) f32 {
    const tt = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(frames));
    const c = @cos(0.5 * std.math.pi * tt);
    return c * c;
}

// ------------------------------------------------------------- tests

const t = std.testing;

fn testModule(gpa: std.mem.Allocator) !*itf.Module {
    const m = try itf.Module.createSeeded(gpa, "bounce-test");
    errdefer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    var saw: [2000]i16 = undefined;
    // in i32: the usize form underflowed for the ramp's first half and
    // was right only by two's-complement wrap in ReleaseFast (s128b —
    // a checked overflow in Debug); the same samples either way
    for (&saw, 0..) |*s, i| s.* = @intCast(@as(i32, @intCast(i % 200)) * 250 - 25000);
    _ = try m.appendSample("saw", "saw.wav", 8363, 1, &saw);
    // ch0 plays the beep, ch1 the saw — distinct stems by construction
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 0] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 1] = .{ .note = 57, .ins = 2 };
    m.patterns[0].cells[16 * itf.MAX_CHANNELS + 0] = .{ .note = 63, .ins = 1 };
    return m;
}

/// The test's document: a Song owning `testModule`.
fn testSong(gpa: std.mem.Allocator) !*song_mod.Song {
    const m = try testModule(gpa);
    errdefer m.deinit();
    const doc = try song_mod.Song.create(gpa);
    doc.module = m;
    return doc;
}

/// A MemSink in miniature (the app has the real one, wavfile.zig): the
/// library's tests own their own conduit now the Job does no I/O.
const Collect = struct {
    data: std.ArrayList(f32) = .{},
    gpa: std.mem.Allocator,
    fn write(ctx: *anyopaque, x: []const f32) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        try self.data.appendSlice(self.gpa, x);
    }
    fn sink(self: *Collect) Sink {
        return .{ .ctx = self, .write = write };
    }
};

fn runMem(gpa: std.mem.Allocator, spec_in: Spec) !struct { data: []f32, stats: Stats } {
    var spec = spec_in;
    var col = Collect{ .gpa = gpa };
    defer col.data.deinit(gpa);
    spec.sink = col.sink();
    const job = try Job.create(gpa, spec);
    defer job.destroy();
    const st = try job.runToEnd();
    return .{ .data = try gpa.dupe(f32, col.data.items), .stats = st };
}

test "render job: deterministic, and the cap cuts at the exact frame" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const spec = Spec{ .sample_rate = 48000, .max_frames = 5000, .song = doc };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    const b = try runMem(gpa, spec);
    defer gpa.free(b.data);
    try t.expectEqual(@as(u64, 5000), a.stats.frames);
    try t.expectEqual(@as(usize, 10000), a.data.len); // frames * 2, not span-rounded
    try t.expectEqualSlices(f32, a.data, b.data); // fixed-seed xorshift + zeroed DSP
    try t.expect(a.stats.peak > 0.05);
}

test "render job: the VisitedMap ends a song that ends" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const r = try runMem(gpa, .{ .sample_rate = 48000, .max_frames = 600 * 48000, .song = doc });
    defer gpa.free(r.data);
    // one pass of pattern 0 at 6/125 (0.12 s/row); the map ends it, not
    // the cap — allow span rounding for the span the end fires inside
    const expected: u64 = @as(u64, doc.module.?.patterns[0].rows) * 5760; // rows * 0.12 s * 48 k
    try t.expect(r.stats.frames >= expected -| CHUNK);
    try t.expect(r.stats.frames <= expected + 2 * CHUNK);
    try t.expectEqual(r.stats.frames * 2, r.data.len);
}

test "render job: fade is the same render times the ramp, tail ~zero" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const dry = try runMem(gpa, .{ .sample_rate = 48000, .max_frames = 48000, .song = doc });
    defer gpa.free(dry.data);
    const wet = try runMem(gpa, .{
        .sample_rate = 48000,
        .max_frames = 48000,
        .fade_frames = 24000,
        .song = doc,
    });
    defer gpa.free(wet.data);
    try t.expectEqual(dry.data.len, wet.data.len);
    const fade_start: usize = (48000 - 24000) * 2;
    // before the ring: byte-identical
    try t.expectEqualSlices(f32, dry.data[0..fade_start], wet.data[0..fade_start]);
    // inside: exactly dry * cos^2 (same floats, same multiply)
    var i: usize = fade_start;
    var frame: usize = 0;
    while (i < wet.data.len) : ({
        i += 2;
        frame += 1;
    }) {
        const tt = @as(f32, @floatFromInt(frame + 1)) / 24000.0;
        const c = @cos(0.5 * std.math.pi * tt);
        const g = c * c;
        try t.expectEqual(dry.data[i] * g, wet.data[i]);
        try t.expectEqual(dry.data[i + 1] * g, wet.data[i + 1]);
    }
    // and the last frame is inaudible
    try t.expect(@abs(wet.data[wet.data.len - 2]) < 1e-3);
    try t.expect(@abs(wet.data[wet.data.len - 1]) < 1e-3);
}

test "render job: stems sum to the mix (virgin room, the linear law)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const base = Spec{ .sample_rate = 48000, .max_frames = 24000, .song = doc };
    const mix = try runMem(gpa, base);
    defer gpa.free(mix.data);
    var s0 = base;
    s0.solo = .{ .chan = 0 };
    const a = try runMem(gpa, s0);
    defer gpa.free(a.data);
    var s1 = base;
    s1.solo = .{ .chan = 1 };
    const b = try runMem(gpa, s1);
    defer gpa.free(b.data);
    try t.expectEqual(mix.data.len, a.data.len);
    try t.expectEqual(mix.data.len, b.data.len);
    var worst: f32 = 0;
    for (mix.data, a.data, b.data) |mv, av, bv| {
        const d = @abs(mv - (av + bv));
        if (d > worst) worst = d;
    }
    try t.expect(worst < 1e-5);
    // and each stem really is PART of the mix, not the whole of it
    var pa: f32 = 0;
    var pb: f32 = 0;
    for (a.data) |v| pa = @max(pa, @abs(v));
    for (b.data) |v| pb = @max(pb, @abs(v));
    try t.expect(pa > 0.01 and pb > 0.01);
}

test "M39 scoped job: CUT is sample-exact row math, deterministic" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    // 16 rows at speed 6 / tempo 125 / 48k: 16 * 6 * 960 frames, exact
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .song = doc };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 16 * 6 * 960), a.stats.frames);
    try t.expectEqual(@as(usize, 16 * 6 * 960 * 2), a.data.len);
    const b = try runMem(gpa, spec);
    defer gpa.free(b.data);
    try t.expect(std.mem.eql(f32, a.data, b.data));
}

test "M39 scoped job: the channel masks are the stem law (linear sum)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    var base = Spec{ .sample_rate = 48000, .max_frames = 500_000, .song = doc };
    base.scope = .{ .pattern = 0, .row0 = 0, .row1 = 7 };
    const mix = try runMem(gpa, base);
    defer gpa.free(mix.data);
    var s0 = base;
    s0.scope.?.glance = ~@as(u64, 1); // ch0 only
    const a = try runMem(gpa, s0);
    defer gpa.free(a.data);
    var s1 = base;
    s1.scope.?.glance = ~@as(u64, 2); // ch1 only
    const b = try runMem(gpa, s1);
    defer gpa.free(b.data);
    try t.expectEqual(mix.data.len, a.data.len);
    var worst: f32 = 0;
    for (mix.data, a.data, b.data) |mv, av, bv| {
        const d = @abs(mv - (av + bv));
        if (d > worst) worst = d;
    }
    try t.expect(worst < 1e-5);
    var pa: f32 = 0;
    var pb: f32 = 0;
    for (a.data) |v| pa = @max(pa, @abs(v));
    for (b.data) |v| pb = @max(pb, @abs(v));
    try t.expect(pa > 0.01 and pb > 0.01);
}

test "M39 scoped job: RING adds exactly tail_frames after the sweep" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .song = doc };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15, .tail_frames = 1234 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 16 * 6 * 960 + 1234), a.stats.frames);
}

test "M39 scoped job: a Cxx departure ends the strip at the jump tick" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    // C00 on row 8: row 8 still plays whole, then the wrap to row 0 is
    // a departure — 9 rows, not 16
    doc.module.?.patterns[0].cells[8 * itf.MAX_CHANNELS + 0] = .{ .fx = 3, .fxparam = 0 };
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .song = doc };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 9 * 6 * 960), a.stats.frames);
}

test "M39 bounceMasks: each family's silence lives in its own space" {
    var r = sidrig.Rig.init();
    r.chips[0].model = .mos8580;
    // an SD selection: chip 0's home channels 52..54
    var sc = bounceMasks(r, 52, 54);
    try t.expectEqual(@as(u16, 0xFF8), sc.gate); // voices 0..2 kept
    try t.expectEqual(@as(u8, 0xF), sc.dust);
    try t.expectEqual(@as(u8, 0xFF), sc.dusk);
    // SID-bound channels keep glance 0 (their silence is the gate's)
    try t.expect(sc.glance & r.sdMask() == 0);
    // every plain PCM channel is glanced off
    try t.expect(sc.glance & 1 == 1);
    // a DUST slot-1 selection (channel 49): slot bit 1 kept, chip gated
    sc = bounceMasks(r, 49, 49);
    try t.expectEqual(@as(u8, 0xD), sc.dust);
    try t.expectEqual(@as(u16, 0xFFF), sc.gate);
    // no rig (co-play): every chip is gated
    sc = bounceMasks(null, 0, 3);
    try t.expectEqual(@as(u16, 0xFFF), sc.gate);
    try t.expect(sc.glance & 0xF == 0);
}

test "M39 scoped job: a masked SD voice is BORN gated (the s104 leak)" {
    // m64's ear, mid hand-pass: a one-voice mark still carried the
    // OTHER voices. The masks were stored before the first render
    // span, but the first TICK's gate-ons landed before the first
    // span-head latch — every masked voice sang a whole chunk plus
    // its release. wireUp primes the latch now; this is the pin.
    // The chip plays SW's own default patch (the std patch) so the
    // test needs no fixture file and no pool road.
    const gpa = t.allocator;
    const doc = try song_mod.Song.create(gpa);
    defer doc.destroy();
    const m = try itf.Module.createSeeded(gpa, "bounce-sd");
    doc.module = m;
    // chip 0's home columns: voice 1 low, voice 2 high, voice 3 EMPTY
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 52] = .{ .note = 49, .ins = 1 };
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 53] = .{ .note = 85, .ins = 1 };
    doc.rig.chips[0].model = .mos8580;
    doc.swi_pool.insts[0] = swinst.defaultInstrument();
    var rms: [3]f64 = undefined;
    for (0..3) |v| {
        var sp = Spec{
            .sample_rate = 48000,
            .max_frames = 500_000,
            .song = doc,
        };
        var sc = bounceMasks(doc.rig, 52 + v, 52 + v);
        sc.pattern = 0;
        sc.row0 = 0;
        sc.row1 = 7;
        sp.scope = sc;
        const r = try runMem(gpa, sp);
        defer gpa.free(r.data);
        var acc: f64 = 0;
        for (r.data) |x| acc += @as(f64, x) * x;
        rms[v] = @sqrt(acc / @as(f64, @floatFromInt(@max(r.data.len, 1))));
    }
    // the two sounding voices sound alone...
    try t.expect(rms[0] > 0.005);
    try t.expect(rms[1] > 0.005);
    // ... and the EMPTY voice's solo is SILENCE. Before the prime it
    // held both neighbours for a chunk + tails (rms near the mix's).
    try t.expect(rms[2] < 0.0005);
    try t.expect(rms[2] * 50.0 < rms[0]);
}

test "XXI.d: duration() is what --render ends on — the job's mixed frames, its file span-rounded" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    var spec = Spec{ .sample_rate = 48000, .max_frames = 600 * 48000, .song = doc };
    var col = Collect{ .gpa = gpa };
    defer col.data.deinit(gpa);
    spec.sink = col.sink();
    const job = try Job.create(gpa, spec);
    defer job.destroy();
    const st = try job.runToEnd();
    const mixed = job.eng.?.framesMixed();
    const host = try graph.Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer host.destroy();
    const dur = try host.duration(600 * 48000);
    try t.expectEqual(mixed, dur);
    // the file is the render span-rounded — and a song whose end lands
    // EXACTLY on a chunk edge (this one: 90 x 4096) is only seen ended
    // by the next chunk's first tick, so that chunk (silence) is pushed
    // too: `dur + CHUNK`, never less than `dur`
    try t.expect(st.frames >= dur and st.frames <= dur + CHUNK);
}

// ---------------------------------------------- XXXV.5b THE EXPORT'S TAIL

const TAIL = 96000; // 2 s

/// Samples of frames `a`..`b` (exclusive), their RMS over both channels.
fn rmsOf(data: []const f32, a: u64, b: u64) f64 {
    var acc: f64 = 0;
    for (data[@intCast(a * 2)..@intCast(b * 2)]) |x| acc += @as(f64, x) * x;
    return @sqrt(acc / @as(f64, @floatFromInt((b - a) * 2)));
}

/// TAIL OFF against 2 s over one song that ends in frame `end`: the same
/// samples up to there, then exactly the tail, silent on its last frame.
/// Returns the tail's level from 0.1 to 0.6 s and from 1.0 to 1.6 s.
fn expectTail(gpa: std.mem.Allocator, doc: *const song_mod.Song, end: u64) ![2]f64 {
    const spec = Spec{ .sample_rate = 48000, .max_frames = 600 * 48000, .song = doc };
    const off = try runMem(gpa, spec);
    defer gpa.free(off.data);
    var with = spec;
    with.tail_frames = TAIL;
    const on = try runMem(gpa, with);
    defer gpa.free(on.data);
    try t.expectEqual(end + TAIL, on.stats.frames);
    try t.expectEqual((end + TAIL) * 2, on.data.len);
    try t.expectEqualSlices(f32, off.data[0..@intCast(end * 2)], on.data[0..@intCast(end * 2)]);
    // CUT, for a loop: the same samples, and not one frame after the song
    var exact = spec;
    exact.exact_end = true;
    const cut = try runMem(gpa, exact);
    defer gpa.free(cut.data);
    try t.expectEqual(end, cut.stats.frames);
    try t.expectEqualSlices(f32, off.data[0..@intCast(end * 2)], cut.data);
    try t.expectEqual(@as(f32, 0), on.data[on.data.len - 1]);
    try t.expectEqual(@as(f32, 0), on.data[on.data.len - 2]);
    // FADE on top is the file's end, as ever: the same length, quieter there
    with.fade_frames = 48000;
    const faded = try runMem(gpa, with);
    defer gpa.free(faded.data);
    try t.expectEqual(on.data.len, faded.data.len);
    const from: usize = @intCast((end + TAIL - 48000) * 2);
    try t.expectEqualSlices(f32, on.data[0..from], faded.data[0..from]);
    return .{
        rmsOf(on.data, end + 4800, end + 28800),
        rmsOf(on.data, end + 48000, end + 76800),
    };
}

test "XXXV.5b TAIL: a held loop that never fades ends in nothing, a plain one fades by itself" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const m = doc.module.?;
    m.patterns[0].rows = 16;
    for (m.samples[0..1]) |*smp| {
        smp.flags.loop = true;
        smp.loop_begin = 0;
        smp.loop_end = 2000;
    }
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 1] = .{};
    // no instrument: gone within half a second
    const plain = try expectTail(gpa, doc, 16 * 5760);
    try t.expect(plain[0] > 0.001 and plain[1] < plain[0] / 100);
    // an I## of fadeout 0 holds its level to the last quarter second
    m.flags.instruments = true;
    const ins = try m.appendInstrument("held", 1);
    m.instruments[ins - 1].fadeout = 0;
    m.instruments[ins - 1].vol_env.on = true;
    m.instruments[ins - 1].vol_env.nodes = 2;
    m.instruments[ins - 1].vol_env.points[0] = .{ .value = 64 };
    m.instruments[ins - 1].vol_env.points[1] = .{ .tick = 100, .value = 64 };
    m.instruments[ins - 1].vol_env.loop = true;
    m.instruments[ins - 1].vol_env.loop_end = 1;
    for ([_]usize{ 0, 16 }) |r| m.patterns[0].cells[r * itf.MAX_CHANNELS] = .{ .note = 61, .ins = ins };
    const held = try expectTail(gpa, doc, 16 * 5760);
    try t.expect(held[0] > 0.01 and held[1] > held[0] * 0.9);
}

test "XXXV.5b TAIL: a SID note, DUST, DUSK and a reverb ring over the end" {
    const gpa = t.allocator;
    const Kind = enum { sid, dust, dusk, reverb };
    for ([_]Kind{ .sid, .dust, .dusk, .reverb }) |kind| {
        const doc = try testSong(gpa);
        defer doc.destroy();
        const m = doc.module.?;
        m.patterns[0].rows = 16;
        for (m.patterns[0].cells) |*c| c.* = .{};
        const row = 14 * itf.MAX_CHANNELS;
        switch (kind) {
            .sid => {
                doc.rig.chips[0].model = .mos8580;
                doc.swi_pool.insts[0] = swinst.defaultInstrument();
                doc.swi_pool.insts[0].data[swinst.OFF_SR] = 0xFA; // release A: 1.5 s
                m.patterns[0].cells[row + 52] = .{ .note = 49, .ins = 1 };
            },
            .dust => {
                doc.rig.dust[0].on = true;
                m.patterns[0].cells[row + sidrig.DUST_BASE] = .{ .note = 49, .ins = 1 };
            },
            .dusk => {
                doc.rig.dusk[0].on = true;
                m.patterns[0].cells[row + sidrig.DUSK_BASE] = .{ .note = 49, .ins = 1 };
            },
            .reverb => {
                m.patterns[0].cells[row + 0] = .{ .note = 61, .ins = 1 };
                doc.room.chan_send[0][@intFromEnum(@import("audio/fx.zig").Unit.reverb)] = 64;
                doc.room.fx.reverb.on = true;
            },
        }
        const level = try expectTail(gpa, doc, 16 * 5760);
        errdefer std.debug.print("{s}: {d:.6} {d:.6}\n", .{ @tagName(kind), level[0], level[1] });
        try t.expect(level[0] > 0.0001);
        try t.expect(level[1] < level[0]);
    }
}

test "XXXV.5b TAIL: a jump into itself, one row, every stem, and the cap" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const m = doc.module.?;
    // B00 on row 8: the song comes back to where it was, and that ends it
    m.patterns[0].cells[8 * itf.MAX_CHANNELS + 2] = .{ .fx = 2, .fxparam = 0 };
    _ = try expectTail(gpa, doc, 9 * 5760);
    // MIX and every stem have one length
    var spec = Spec{ .sample_rate = 48000, .max_frames = 600 * 48000, .song = doc, .tail_frames = TAIL };
    for ([_]?Solo{ .{ .chan = 0 }, .{ .chan = 1 }, .{ .chan = 7 } }) |so| {
        spec.solo = so;
        const r = try runMem(gpa, spec);
        defer gpa.free(r.data);
        try t.expectEqual(@as(u64, 9 * 5760 + TAIL), r.stats.frames);
    }
    spec.solo = null;
    // the cap in front of the song's end ends the file, and there is no tail
    spec.max_frames = 9 * 5760 - 100;
    const cut = try runMem(gpa, spec);
    defer gpa.free(cut.data);
    var plain = spec;
    plain.tail_frames = 0;
    const today = try runMem(gpa, plain);
    defer gpa.free(today.data);
    try t.expectEqual(spec.max_frames, cut.stats.frames);
    try t.expectEqualSlices(f32, today.data, cut.data);
    // ... and a cap inside the tail does not cut it
    spec.max_frames = 9 * 5760 + 100;
    const over = try runMem(gpa, spec);
    defer gpa.free(over.data);
    try t.expectEqual(@as(u64, 9 * 5760 + TAIL), over.stats.frames);
    // a song of one row
    m.patterns[0].cells[8 * itf.MAX_CHANNELS + 2] = .{};
    m.patterns[0].rows = 1;
    _ = try expectTail(gpa, doc, 5760);
}

test "XXXV.5b TAIL: a co-play's tune lets go with the song, and plays no row after it" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const m = doc.module.?;
    m.patterns[0].rows = 16;
    for (m.patterns[0].cells) |*c| c.* = .{};
    const sm = try swmod.createTemplate(gpa, 1);
    doc.sw_module = sm;
    // a note on every second row of a phrase that loops for ever
    try t.expect(sm.setSeq(0, &[_]u8{ 1, 0xFF, 0x00 }));
    const rows = [_]swmod.Row{ .{ .note = 0x30, .ins = 1 }, .{} };
    try t.expect(sm.setPatternRows(0, &rows));
    doc.adoptSwmChips();
    const end = 16 * 5760;
    const level = try expectTail(gpa, doc, end);
    try t.expect(level[1] < 0.001);

    const job = try Job.create(gpa, .{
        .sample_rate = 48000,
        .max_frames = 600 * 48000,
        .song = doc,
        .tail_frames = TAIL,
    });
    defer job.destroy();
    const sp = job.eng.?.sw_player.?;
    while (job.eng.?.tailFrom() == null) _ = try job.step(1);
    const notes = sp.note_trig[0].load(.monotonic);
    try t.expect(notes > 3);
    _ = try job.runToEnd();
    try t.expectEqual(notes, sp.note_trig[0].load(.monotonic));
}
