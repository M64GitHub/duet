//! THE WAV SHEET (XXXI, m64's s174 idea) — an instrument rendered as a
//! multisample: N notes a semitone apart, each in its own equal-length
//! slice of NOTE + TAIL, so a sampler (the Dirtywave M8, a DAW) can split
//! the file into N equal parts and play the instrument from them.
//!
//! The authority is `plans/XXXI.md`. The library half, beside the bounce:
//! a stepping `Job` that does no I/O — it hands interleaved f32 slices to
//! the bounce's own `Sink`, and the app writes the wav (and normalizes,
//! and folds to mono: `normalizeGain`, `toMono` are here, pure).
//!
//! EVERY SLICE IS THE NOTE PLAYED ALONE. One fresh `Engine` per note over
//! one shadow of the Song (taken `bare` when the mixer is off — the
//! bounce's honesty switch), so a slice starts from cold chips, a cold
//! player and cold racks, exactly as if nothing had played before it:
//! slice k of a sheet IS a one-note sheet at note k, byte for byte. The
//! note goes in through the KEYBOARD's road (`Engine.noteOn`), the one the
//! piano and the C ABI take, so the sheet is what jamming plays.

const std = @import("std");
const graph = @import("graph.zig");
const song_mod = @import("song.zig");
const bounce = @import("bounce.zig");

pub const Sink = bounce.Sink;

/// The note values the dialog offers, in ROWS at four rows to the beat:
/// 1/16 is one row, 1/1 sixteen.
pub const Value = enum(u8) {
    none, // the TAIL's "no tail" (never a NOTE length)
    sixteenth,
    eighth,
    quarter,
    half,
    whole,

    pub fn rows(self: Value) u32 {
        return switch (self) {
            .none => 0,
            .sixteenth => 1,
            .eighth => 2,
            .quarter => 4,
            .half => 8,
            .whole => 16,
        };
    }

    pub fn label(self: Value) []const u8 {
        return switch (self) {
            .none => "--",
            .sixteenth => "1/16",
            .eighth => "1/8",
            .quarter => "1/4",
            .half => "1/2",
            .whole => "1/1",
        };
    }

    /// `1/8` -> .eighth (the CLI's spelling), `--`/`0`/`none` -> .none
    pub fn parse(s: []const u8) ?Value {
        if (std.mem.eql(u8, s, "--") or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "none")) return .none;
        for (std.enums.values(Value)) |v| {
            if (v != .none and std.mem.eql(u8, s, v.label())) return v;
        }
        return null;
    }
};

/// Frames in one ROW at IT's `speed`/`tempo` and `rate`: a tick is
/// `floor(2.5 * rate / tempo)` whole samples (THE TICK TRUNCATES, s147 —
/// the player's own law), a row `speed` ticks.
pub fn rowFrames(rate: u32, speed: u8, tempo: u8) u64 {
    const tp: u64 = @max(tempo, 32);
    const tick = (@as(u64, rate) * 5) / (2 * tp);
    return tick * @max(@as(u64, speed), 1);
}

/// The cos^2 fade at each slice's end, so a cut release never clicks.
pub const FADE_MS: u32 = 5;

pub const Spec = struct {
    /// THE SONG whose instrument this is; shadowed at `create` (the
    /// bounce's rule: the sheet is a pure function of the document as it
    /// stood). It must outlive the job — the modules are shared.
    song: *const song_mod.Song,
    /// WHAT the piano would play: its family and target (slot, patch,
    /// instrument). The note fields are ignored — the job sets them.
    target: graph.Jam,
    /// The first key as an SW note (1 = C-1): the jam octave's C is
    /// `octave * 12 + 1`. PCM, DUST and DUSK take it +12 (the piano's
    /// own mapping, `itJamNote`).
    first_sw: u8,
    notes: u8 = 16,
    note_frames: u64,
    tail_frames: u64 = 0,
    sample_rate: u32 = 44100,
    /// false = the shadow taken BARE: the raw instrument, no strip, no
    /// sends, no master chain
    mixer: bool = true,
    sink: Sink = bounce.discard,
};

pub const Stats = struct {
    slices: u32 = 0,
    slice_frames: u64 = 0,
    peak: f32 = 0,
    /// notes past the top of the range (SW 95 / IT 120) were capped
    capped: u32 = 0,
};

pub const Status = union(enum) { running, done: Stats };

/// The highest SW note the piano sends (`jamNoteVal`'s cap, 0x5F).
pub const SW_TOP: u8 = 0x5F;

pub const Job = struct {
    alloc: std.mem.Allocator,
    spec: Spec,
    shadow: *song_mod.Song,
    buf: []f32,
    k: u32 = 0,
    stats: Stats = .{},

    pub fn create(alloc: std.mem.Allocator, spec: Spec) !*Job {
        if (spec.notes == 0 or spec.note_frames == 0) return error.EmptySheet;
        const shadow = try song_mod.Song.shadow(alloc, spec.song, !spec.mixer);
        errdefer shadow.destroy();
        const frames = spec.note_frames + spec.tail_frames;
        const buf = try alloc.alloc(f32, @intCast(frames * 2));
        errdefer alloc.free(buf);
        const self = try alloc.create(Job);
        self.* = .{ .alloc = alloc, .spec = spec, .shadow = shadow, .buf = buf };
        self.stats.slice_frames = frames;
        return self;
    }

    pub fn destroy(self: *Job) void {
        self.alloc.free(self.buf);
        self.shadow.destroy();
        self.alloc.destroy(self);
    }

    /// The key of slice `k` as the job will play it (for the receipt and
    /// the tests): the SW note, capped where the piano caps it.
    pub fn swNote(self: *const Job, k: u32) u8 {
        const n: u32 = @as(u32, self.spec.first_sw) + k;
        return @intCast(@min(n, SW_TOP));
    }

    fn jamFor(self: *const Job, k: u32) graph.Jam {
        const sw = self.swNote(k);
        const it: u8 = @min(sw + 12, 120);
        return switch (self.spec.target) {
            .pcm => |x| .{ .pcm = .{ .note = it, .ins = x.ins } },
            .sw => |x| .{ .sw = .{ .note = sw, .ins = x.ins } },
            .dust => |x| .{ .dust = .{ .slot = x.slot, .note = it, .patch = x.patch } },
            .dusk => |x| .{ .dusk = .{ .slot = x.slot, .note = it, .patch = x.patch } },
        };
    }

    /// One slice per call: a fresh Engine, the note on at frame 0, off at
    /// `note_frames`, the tail, the fade — then the slice to the sink.
    pub fn step(self: *Job) !Status {
        if (self.k >= self.spec.notes) return .{ .done = self.stats };
        const k = self.k;
        if (@as(u32, self.spec.first_sw) + k > SW_TOP) self.stats.capped += 1;
        const eng = try graph.Engine.create(self.alloc, self.shadow, .{
            .sid_mute = self.shadow.sid_mute,
        }, .{
            .sample_rate = self.spec.sample_rate,
            .loop = .once,
            .jam = true, // the keyboard's own chip for an S## note
        });
        defer eng.destroy();
        const j = self.jamFor(k);
        _ = eng.noteOn(j);
        const nf: usize = @intCast(self.spec.note_frames);
        renderInto(eng, self.buf[0 .. nf * 2]);
        eng.noteOff(j);
        renderInto(eng, self.buf[nf * 2 ..]);
        fadeTail(self.buf, self.spec.sample_rate);
        for (self.buf) |x| self.stats.peak = @max(self.stats.peak, @abs(x));
        try self.spec.sink.write(self.spec.sink.ctx, self.buf);
        self.k += 1;
        self.stats.slices = self.k;
        if (self.k >= self.spec.notes) return .{ .done = self.stats };
        return .running;
    }

    pub fn runToEnd(self: *Job) !Stats {
        while (true) {
            switch (try self.step()) {
                .running => {},
                .done => |s| return s,
            }
        }
    }
};

/// The engine renders in bounce-sized calls (the chunk law's size): the
/// note-off lands at an exact frame because the caller splits there.
fn renderInto(eng: *graph.Engine, out: []f32) void {
    var at: usize = 0;
    while (at < out.len) {
        const n = @min(out.len - at, bounce.CHUNK * 2);
        @memset(out[at .. at + n], 0);
        eng.render(out[at .. at + n]);
        at += n;
    }
}

/// The last FADE_MS of a slice, cos^2 down to 0 (the start untouched).
pub fn fadeTail(slice: []f32, rate: u32) void {
    const frames = slice.len / 2;
    const f: usize = @min(@as(usize, rate * FADE_MS / 1000), frames);
    if (f == 0) return;
    for (0..f) |i| {
        const x = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(f));
        const g = std.math.cos(x * std.math.pi / 2.0);
        const fr = frames - f + i;
        slice[fr * 2] *= g * g;
        slice[fr * 2 + 1] *= g * g;
    }
}

/// NORMALIZE: ONE gain for the whole sheet so its peak lands at `target`
/// (linear; −1 dBFS ≈ 0.891) — the notes keep their relative levels. 1
/// for a silent sheet.
pub fn normalizeGain(samples: []const f32, target: f32) f32 {
    var peak: f32 = 0;
    for (samples) |x| peak = @max(peak, @abs(x));
    return if (peak > 1e-9) target / peak else 1;
}

/// MONO: L+R over 2, in place; returns the mono prefix of the slice.
pub fn toMono(interleaved: []f32) []f32 {
    const frames = interleaved.len / 2;
    for (0..frames) |i| interleaved[i] = 0.5 * (interleaved[i * 2] + interleaved[i * 2 + 1]);
    return interleaved[0..frames];
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "sheet: the note values in rows, and a row at the song's tempo" {
    try t.expectEqual(@as(u32, 1), Value.sixteenth.rows());
    try t.expectEqual(@as(u32, 16), Value.whole.rows());
    try t.expectEqual(Value.eighth, Value.parse("1/8").?);
    try t.expectEqual(Value.none, Value.parse("--").?);
    try t.expectEqual(@as(?Value, null), Value.parse("1/3"));
    // 44.1 kHz, speed 6, tempo 125: a tick is floor(882) = 882, a row 5292
    try t.expectEqual(@as(u64, 5292), rowFrames(44100, 6, 125));
    // a tick that does not divide truncates (s147's law)
    try t.expectEqual(@as(u64, 6 * 821), rowFrames(48000, 6, 146)); // 821.9 -> 821
}

test "sheet: the fade ends at silence and leaves the start alone; normalize and mono" {
    var s: [2000]f32 = @splat(1);
    fadeTail(&s, 44100); // 5 ms = 220 frames
    try t.expectEqual(@as(f32, 1), s[0]);
    try t.expect(@abs(s[s.len - 1]) < 1e-6 and @abs(s[s.len - 2]) < 1e-6);
    try t.expectEqual(@as(f32, 1), s[2 * (1000 - 221)]);
    const xs = [_]f32{ 0.25, -0.5, 0.1, 0 };
    try t.expectApproxEqAbs(@as(f32, 1.782), normalizeGain(&xs, 0.891), 1e-3);
    try t.expectEqual(@as(f32, 1), normalizeGain(&[_]f32{ 0, 0 }, 0.891));
    var st = [_]f32{ 1, 0, 0.5, 0.5, -1, 1 };
    const m = toMono(&st);
    try t.expectEqualSlices(f32, &.{ 0.5, 0.5, 0 }, m);
}
