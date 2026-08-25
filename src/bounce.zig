//! THE BOUNCE (M18): the offline render as a STEPPING JOB.
//!
//! One construction, three callers: `--render` (the CLI loops it to
//! completion), the export popup (a few spans per UI frame — chunked
//! in the frame loop, NO thread, m64's ruling), and the stems loop
//! (one fresh job per strip). The job owns everything the render
//! needs — its Room COPY, `room_gen`, the MasterChain, Player,
//! VisitedMap, engines, the streaming writer — so a live session and
//! a running bounce never share mutable state. `wireRoom`/`mc.wire`
//! point INTO the job: it is heap-created and MUST NOT MOVE (the
//! Session's own rule, one struct over).
//!
//! The audio path IS the live callback's since XXI.a (s127): the job
//! drives a `graph.Engine` — THE ONE ASSEMBLY the device callback also
//! drives — over its own pinned copies of the document. A bounce over a
//! virgin room is byte-identical to the pre-M17 render BY CONSTRUCTION
//! (bypass = the literal old code path), and the CLI and the popup are
//! byte-identical to each other because they are this file.
//!
//! The wiring glue (LiveRig, CoPlay, wireHybrid, addSwmSids) and the
//! stem laws (Solo, BlockScope, bounceMasks) live in graph.zig now, the
//! Engine beside them — the one-chip-loop law: glue exists ONCE, or
//! fixing one copy misses the other. What is left here is the SINK
//! side: the chunk loop, the exact cut, the fade ring, the stats.

const std = @import("std");
const itf = @import("it/format.zig");
const wav = @import("audio/wav.zig");
const dsp = @import("audio/dsp.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const sidrig = @import("sid/rig.zig");
const graph = @import("graph.zig"); // THE GRAPH IS ONE (XXI.a)
const song_mod = @import("song.zig"); // THE SONG IS ONE (XXI.b)

// the laws the Engine applies, re-said here for the callers that
// spell them `render.Solo` / `render.BlockScope` / `render.bounceMasks`
pub const Solo = graph.Solo;
pub const BlockScope = graph.BlockScope;
pub const bounceMasks = graph.bounceMasks;

/// The render span. 4096 frames — the offline block size since M4;
/// progress granularity for the popup's bar (~85 ms at 48 kHz).
pub const CHUNK = 4096;

// ------------------------------------------------------------- the job

pub const Sink = enum { file, mem };

pub const Spec = struct {
    sample_rate: u32,
    /// The output path (.file sink). The job never overwrites checks —
    /// uniquify BEFORE building the spec (uniquePath below).
    path: []const u8 = "",
    format: wav.Format = .pcm16,
    sink: Sink = .file,
    /// The cap, in frames — ALWAYS set (AUTO length backs itself with a
    /// safety cap). The VisitedMap end may fire first; the file is cut
    /// at the exact frame either way.
    max_frames: u64,
    /// 0 = no fade. Otherwise the tail ring holds this many frames and
    /// finalize applies the cos^2 ramp — natural end included (m64's
    /// ruling: fade is ALWAYS available).
    fade_frames: u64 = 0,

    /// THE SONG the job renders (XXI.b). The job takes a SHADOW of it at
    /// `create` — the module pointers shared, every by-value part (the
    /// rig, the room, the saved mutes, the chord table, the two patch
    /// banks) COPIED — so a render is a pure function of the document
    /// as it stood, and nothing the session edits mid-bounce can move a
    /// sample. The Song must outlive the job (the modules are shared).
    song: *const song_mod.Song,
    /// `--bare`, the honesty switch (SETTLED § `bare` IS A RENDER FACT):
    /// the song files only — the shadow gets a virgin room and no saved
    /// SID mutes. Chords and the synth banks are SONG data and stay.
    bare: bool = false,
    solo: ?Solo = null,
    /// M39: the block bounce's strip — either/or with `solo` in
    /// practice (the bounce is its own kind of solo).
    scope: ?BlockScope = null,
};

pub const Stats = struct {
    frames: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,
    /// max compressor / limiter gain reduction over the render, dB
    /// (0 when bypassed) — the mastering receipt.
    gr_comp_db: f32 = 0,
    gr_lim_db: f32 = 0,
};

pub const Status = union(enum) { running, done: Stats };

pub const Job = struct {
    alloc: std.mem.Allocator,
    spec: Spec,

    /// The job's own document (XXI.b): the spec's Song SHADOWED — its
    /// by-value parts copied, the module pointers shared — which the
    /// Engine binds to by pointer, which is why a shadow is heap-made
    /// and never moves. `bare` was applied when it was taken.
    shadow: *song_mod.Song,
    /// THE GRAPH (XXI.a): the players, the chips, the racks, the room's
    /// stages, the automation layer — the live session's own assembly,
    /// bound to the shadow, `loop = .once`, no keyboard.
    eng: ?*graph.Engine = null,

    writer: ?wav.StreamWriter = null,
    mem: std.ArrayList(f32) = .{},
    /// the fade ring: the last fade_frames*2 samples in flight
    tail: []f32 = &.{},
    tail_fill: usize = 0,
    tail_pos: usize = 0,

    total: u64 = 0, // frames rendered AND accounted (written + ring)
    peak: f32 = 0,
    clips: u64 = 0,
    /// Peak since the stepping caller last read it — the popup's
    /// waveform-envelope bar. Same thread (the job is stepped, never
    /// shared), so a plain field: read it, zero it, fold it into a
    /// bar slot.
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

    /// The graph over the job's own pieces (XXI.a: ONE construction —
    /// the live session's, `graph.Engine.build` — so an offline road
    /// can no longer miss what the live path has, which was the whole
    /// of I.4a), then the stem law or the block scope, then the sink.
    fn wireUp(self: *Job) !void {
        const spec = &self.spec;
        const doc = self.shadow;
        // THE STEMS LAW (M18: stems carry linear stages only, so they
        // still sum to the mix — m64's ruling: linear stages superpose,
        // nonlinear ones lie about it). The master DYNAMICS go, the
        // DRIVE's waveshaper and every DUCK go; delay, reverb and chorus
        // are linear and ride along, and the receipt says so. On the
        // job's own room copy, before the graph reads it. (The two
        // stem roads — the CLI's walk and the popup's queue — used to
        // switch the dynamics off themselves, the same two lines twice.)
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
            // the saved per-voice mutes (a `.zon` room fact); BARE
            // passed 0 into the shadow — no performance glances offline
            .sid_mute = doc.sid_mute,
        }, .{
            .sample_rate = spec.sample_rate,
            .loop = .once, // the song-end oracle ends it (the VisitedMap)
            .jam = false, // no keyboard: no chip the song does not name
        });
        self.eng = eng;
        eng.start(); // a render plays from its first frame
        // The stem selection (M18) and M39's block scope: the Engine's
        // laws, each ending in the s104 gate prime — a masked voice is
        // BORN gated instead of singing one chunk first.
        if (spec.solo) |so| eng.setStemSolo(so);

        if (spec.scope) |sc| eng.setScope(sc);

        switch (spec.sink) {
            .file => self.writer = try wav.streamBegin(spec.path, spec.sample_rate, spec.format, 2),
            .mem => {},
        }
        if (spec.fade_frames > 0)
            self.tail = try self.alloc.alloc(f32, @intCast(spec.fade_frames * 2));
    }

    /// Render up to `spans` full CHUNK-frame spans. The WRITE is cut at
    /// the cap (the span prefix is deterministic, so a truncated full
    /// span is byte-identical to the same frames of an exact render) —
    /// this is the I.4a fix for --seconds overshooting by up to 4095
    /// frames.
    pub fn step(self: *Job, spans: u32) !Status {
        if (self.done) return .{ .done = self.stats };
        const eng = self.eng.?;
        var buf: [CHUNK * 2]f32 = undefined;
        var s: u32 = 0;
        while (s < spans) : (s += 1) {
            if (eng.ended() or self.total >= self.spec.max_frames)
                return .{ .done = try self.finalize() };
            // the one audio path: zero, fx.begin, the player (chips
            // and synths inside its spans) or the engine alone, fx,
            // the master chain — and the tap, which nobody reads here
            eng.render(buf[0..]);
            const remain = self.spec.max_frames - self.total;
            var take: usize = @intCast(@min(@as(u64, CHUNK), remain));
            if (self.spec.scope != null and eng.player != null) {
                // M39: the strip ends at an exact frame — never
                // push the chunk's silence past the cut (a bounce
                // with trailing zeros is not loopable). frames_done
                // counts what the player actually mixed; total is
                // what we pushed, 1:1 until the cap.
                const mixed: u64 = eng.framesMixed() - self.total;
                take = @min(take, @as(usize, @intCast(mixed)));
            }
            try self.push(buf[0 .. take * 2]);
            self.total += take;
        }
        if (eng.ended() or self.total >= self.spec.max_frames)
            return .{ .done = try self.finalize() };
        return .running;
    }

    /// Run to completion (the CLI's loop; the popup steps instead).
    pub fn runToEnd(self: *Job) !Stats {
        while (true) {
            switch (try self.step(16)) {
                .running => {},
                .done => |st| return st,
            }
        }
    }

    /// Everything that reaches the sink passes here — so peak and the
    /// clip count describe the FILE (post-fade), not the raw render:
    /// the receipt never claims a peak the fade already took away.
    fn emit(self: *Job, s: []const f32) !void {
        for (s) |v| {
            const a = @abs(v);
            if (a > self.peak) self.peak = a;
            if (a > self.ui_peak) self.ui_peak = a;
            if (a > 1.0) self.clips += 1;
        }
        if (self.writer) |*w| try w.append(s) else try self.mem.appendSlice(self.alloc, s);
    }

    /// Samples flow THROUGH the fade ring into the sink: the ring always
    /// holds the newest fade_frames, finalize ramps whatever it holds.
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
            // materialize the ring in stream order, ramp, emit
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
                const tt = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(frames));
                const c = @cos(0.5 * std.math.pi * tt);
                const g = c * c;
                scratch[i * 2] *= g;
                scratch[i * 2 + 1] *= g;
            }
            try self.emit(scratch);
        }
        if (self.writer) |*w| {
            try w.finish();
            self.writer = null;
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

    /// Abort mid-render: the partial file is discarded AND deleted —
    /// an aborted bounce leaves nothing behind (M18's receipt culture).
    pub fn abortDelete(self: *Job) void {
        if (self.writer) |*w| {
            w.discard();
            self.writer = null;
            std.fs.cwd().deleteFile(self.spec.path) catch {};
        }
    }

    pub fn destroy(self: *Job) void {
        if (self.writer) |*w| {
            w.discard();
            self.writer = null;
        }
        if (self.tail.len > 0) self.alloc.free(self.tail);
        self.mem.deinit(self.alloc);
        if (self.eng) |e| e.destroy();
        self.shadow.destroy(); // after the graph that read it
        self.alloc.destroy(self);
    }
};

// ----------------------------------------------------------- the names

/// If `path` exists, find the first free "-2", "-3", ... spelling
/// (before the extension; a dir just gets the suffix). The bounce
/// NEVER overwrites — this is the whole collision policy (M18).
pub fn uniquePath(buf: []u8, path: []const u8) ![]const u8 {
    if (!exists(path)) return path;
    const ext = std.fs.path.extension(path);
    const base = path[0 .. path.len - ext.len];
    var n: u32 = 2;
    while (n < 1000) : (n += 1) {
        const cand = try std.fmt.bufPrint(buf, "{s}-{d}{s}", .{ base, n, ext });
        if (!exists(cand)) return cand;
    }
    return error.TooManyBounces;
}

fn exists(p: []const u8) bool {
    std.fs.cwd().access(p, .{}) catch return false;
    return true;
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

fn runMem(gpa: std.mem.Allocator, spec_in: Spec) !struct { data: []f32, stats: Stats } {
    var spec = spec_in;
    spec.sink = .mem;
    const job = try Job.create(gpa, spec);
    defer job.destroy();
    const st = try job.runToEnd();
    return .{ .data = try gpa.dupe(f32, job.mem.items), .stats = st };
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

test "uniquePath: the first spelling is kept, collisions count up" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const p0 = try std.fs.path.join(gpa, &.{ root, "song.wav" });
    defer gpa.free(p0);
    var buf: [1024]u8 = undefined;
    try t.expectEqualStrings(p0, try uniquePath(&buf, p0));
    try std.fs.cwd().writeFile(.{ .sub_path = p0, .data = "x" });
    const q1 = try uniquePath(&buf, p0);
    try t.expect(std.mem.endsWith(u8, q1, "song-2.wav"));
    try std.fs.cwd().writeFile(.{ .sub_path = q1, .data = "x" });
    var buf2: [1024]u8 = undefined;
    const q2 = try uniquePath(&buf2, p0);
    try t.expect(std.mem.endsWith(u8, q2, "song-3.wav"));
    // a directory gets the same treatment (stems dirs)
    const d0 = try std.fs.path.join(gpa, &.{ root, "song-stems" });
    defer gpa.free(d0);
    try std.fs.cwd().makeDir(d0);
    const du = try uniquePath(&buf, d0);
    try t.expect(std.mem.endsWith(u8, du, "song-stems-2"));
}

test "XXI.d: duration() is what --render ends on — the job's mixed frames, its file span-rounded" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    var spec = Spec{ .sample_rate = 48000, .max_frames = 600 * 48000, .song = doc };
    spec.sink = .mem;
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

