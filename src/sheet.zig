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

/// A NOTE VALUE, and its tag IS its length in ROWS at four rows to the
/// beat: `--` (the TAIL's "no tail", never a NOTE) is 0, 1/16 one row, 1/1
/// sixteen — and past 1/1 the WHOLE NOTES, 2/1 .. 64/1, sixteen rows each
/// (m64, s175: *"after 1/1 note, that we can increase in full note steps:
/// 2/1, 3/1 ... up to even 64 notes length. Also for the tail"* — for
/// slowly modulating basses). Non-exhaustive: a whole note k/1 is
/// `wholes(k)`; `valid` says which tags are values at all.
pub const Value = enum(u16) {
    none = 0,
    sixteenth = 1,
    eighth = 2,
    quarter = 4,
    half = 8,
    whole = 16,
    _,

    pub const MAX_WHOLES: u16 = 64;
    /// the walk's last place: --, the four fractions, 1/1 .. 64/1
    const LAST_ORD: u16 = 4 + MAX_WHOLES;

    pub fn wholes(k: u16) Value {
        return @enumFromInt(16 * std.math.clamp(k, 1, MAX_WHOLES));
    }

    pub fn rows(self: Value) u32 {
        return @intFromEnum(self);
    }

    pub fn valid(self: Value) bool {
        const r = @intFromEnum(self);
        return switch (r) {
            0, 1, 2, 4, 8 => true,
            else => r % 16 == 0 and r >= 16 and r <= 16 * MAX_WHOLES,
        };
    }

    pub fn label(self: Value) []const u8 {
        return switch (@intFromEnum(self)) {
            0 => "--",
            1 => "1/16",
            2 => "1/8",
            4 => "1/4",
            8 => "1/2",
            else => |r| if (self.valid()) WHOLE_LABELS[r / 16 - 1] else "?",
        };
    }

    /// `1/8` -> .eighth, `12/1` -> twelve whole notes (the CLI's
    /// spelling), `--`/`0`/`none` -> .none
    pub fn parse(s: []const u8) ?Value {
        if (std.mem.eql(u8, s, "--") or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "none")) return .none;
        for ([_]Value{ .sixteenth, .eighth, .quarter, .half }) |v| {
            if (std.mem.eql(u8, s, v.label())) return v;
        }
        if (!std.mem.endsWith(u8, s, "/1")) return null;
        const k = std.fmt.parseInt(u16, s[0 .. s.len - 2], 10) catch return null;
        if (k < 1 or k > MAX_WHOLES) return null;
        return wholes(k);
    }

    /// The walk's place: 0 `--`, 1..4 the fractions, 4 + k the whole k/1.
    fn ord(self: Value) u16 {
        return switch (@intFromEnum(self)) {
            0 => 0,
            1 => 1,
            2 => 2,
            4 => 3,
            8 => 4,
            else => |r| 4 + r / 16,
        };
    }

    fn fromOrd(o: u16) Value {
        return switch (o) {
            0 => .none,
            1 => .sixteenth,
            2 => .eighth,
            3 => .quarter,
            4 => .half,
            else => wholes(o - 4),
        };
    }

    /// ONE STEP along the walk — 1/2, 1/1, 2/1, 3/1 ... — railed at its
    /// ends (`--` only where a TAIL may be none).
    pub fn step(self: Value, dir: i8, with_none: bool) Value {
        const lo: i32 = if (with_none) 0 else 1;
        const o = std.math.clamp(@as(i32, self.ord()) + dir, lo, LAST_ORD);
        return fromOrd(@intCast(o));
    }

    /// THE COARSE HAND (LSDJ's SHIFT+UP/DOWN): double or halve —
    /// 1/16 .. 1/1, 2/1, 4/1 ... 64/1 — railed; the first value at least
    /// twice (or at most half) the length, `--` below 1/16 for a TAIL.
    pub fn stepCoarse(self: Value, dir: i8, with_none: bool) Value {
        const r = self.rows();
        if (dir > 0) {
            const want = @max(r * 2, 1);
            var o: u16 = self.ord();
            while (o < LAST_ORD and fromOrd(o).rows() < want) o += 1;
            return fromOrd(o);
        }
        const want = r / 2;
        var o: u16 = self.ord();
        while (o > 0 and fromOrd(o).rows() > want) o -= 1;
        if (o == 0 and !with_none) return .sixteenth;
        return fromOrd(o);
    }
};

/// "2/1" .. "64/1", built once at compile time (the label of a whole note)
const WHOLE_LABELS: [Value.MAX_WHOLES][]const u8 = blk: {
    @setEvalBranchQuota(100_000); // 64 comptimePrints
    var a: [Value.MAX_WHOLES][]const u8 = undefined;
    for (&a, 0..) |*l, i| l.* = std.fmt.comptimePrint("{d}/1", .{i + 1});
    const out = a;
    break :blk out;
};

/// THE MOST A SHEET MAY HOLD: one hour of audio, at any rate. A 64/1 note
/// with a 64/1 tail on 60 keys at the slowest tempo would be days; the
/// render is kept whole in memory (f32 stereo: 1.4 GB for the hour at 48
/// kHz) and a 16-bit wav's sizes are 32-bit, so the job refuses past
/// this and the dialog says so before it asks.
pub const MAX_SECONDS: u32 = 3600;

/// Would a sheet of `notes` keys, each `slice_frames` long, hold more?
pub fn tooLong(notes: u32, slice_frames: u64, rate: u32) bool {
    return @as(u64, notes) * slice_frames > @as(u64, MAX_SECONDS) * rate;
}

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

/// THE JOB STREAMS (s175): one `step` is ONE engine call — at most
/// `bounce.CHUNK` frames, never across the note-off — so a 64/1 key
/// (minutes of audio) never stalls the frame it is stepped in, and ESC can
/// leave between any two calls. The calls are the very ones the old
/// whole-key render made (the note's frames in CHUNKs, the note-off, the
/// tail's in CHUNKs), and the end's fade is the same per-frame gain applied
/// as each call's frames come by: the bytes of a key do not move.
pub const Job = struct {
    alloc: std.mem.Allocator,
    spec: Spec,
    shadow: *song_mod.Song,
    /// one engine call's frames (the chunk law's size), interleaved
    buf: []f32,
    /// the key being rendered (= the keys finished)
    k: u32 = 0,
    /// that key's Engine, built at its first call and gone at its end
    eng: ?*graph.Engine = null,
    /// frames of the key already rendered, and whether its note is off
    pos: u64 = 0,
    off: bool = false,
    /// the key's peak so far, and the last FINISHED key's (the dialog's bar)
    key_peak: f32 = 0,
    last_key_peak: f32 = 0,
    stats: Stats = .{},

    pub fn create(alloc: std.mem.Allocator, spec: Spec) !*Job {
        if (spec.notes == 0 or spec.note_frames == 0) return error.EmptySheet;
        const frames = spec.note_frames + spec.tail_frames;
        if (tooLong(spec.notes, frames, spec.sample_rate)) return error.SheetTooLong;
        const shadow = try song_mod.Song.shadow(alloc, spec.song, !spec.mixer);
        errdefer shadow.destroy();
        const buf = try alloc.alloc(f32, bounce.CHUNK * 2);
        errdefer alloc.free(buf);
        const self = try alloc.create(Job);
        self.* = .{ .alloc = alloc, .spec = spec, .shadow = shadow, .buf = buf };
        self.stats.slice_frames = frames;
        return self;
    }

    pub fn destroy(self: *Job) void {
        if (self.eng) |e| e.destroy(); // a job left mid-key (ESC)
        self.alloc.free(self.buf);
        self.shadow.destroy();
        self.alloc.destroy(self);
    }

    /// Frames rendered so far, of `totalFrames` — the progress a dialog
    /// draws while one long key is still sounding.
    pub fn framesDone(self: *const Job) u64 {
        return @as(u64, self.k) * self.stats.slice_frames + self.pos;
    }
    pub fn totalFrames(self: *const Job) u64 {
        return @as(u64, self.spec.notes) * self.stats.slice_frames;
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

    /// ONE ENGINE CALL of the current key: its first call builds a fresh
    /// Engine and plays the note at frame 0, the call at `note_frames`
    /// lets it go first, every call's frames get the end's fade where they
    /// reach it and go to the sink; the key's last call ends it.
    pub fn step(self: *Job) !Status {
        if (self.k >= self.spec.notes) return .{ .done = self.stats };
        const k = self.k;
        const nf = self.spec.note_frames;
        const total = self.stats.slice_frames;
        if (self.eng == null) {
            if (@as(u32, self.spec.first_sw) + k > SW_TOP) self.stats.capped += 1;
            const e = try graph.Engine.create(self.alloc, self.shadow, .{
                .sid_mute = self.shadow.sid_mute,
            }, .{
                .sample_rate = self.spec.sample_rate,
                .loop = .once,
                .jam = true, // the keyboard's own chip for an S## note
            });
            _ = e.noteOn(self.jamFor(k));
            self.eng = e;
            self.pos = 0;
            self.off = false;
            self.key_peak = 0;
        }
        const eng = self.eng.?;
        if (!self.off and self.pos >= nf) {
            eng.noteOff(self.jamFor(k));
            self.off = true;
        }
        if (self.pos < total) {
            const seg_end = if (self.pos < nf) nf else total;
            const n: usize = @intCast(@min(seg_end - self.pos, bounce.CHUNK));
            const out = self.buf[0 .. n * 2];
            @memset(out, 0);
            eng.render(out);
            fadeSpan(out, self.pos, total, self.spec.sample_rate);
            for (out) |x| self.key_peak = @max(self.key_peak, @abs(x));
            try self.spec.sink.write(self.spec.sink.ctx, out);
            self.pos += n;
        }
        if (self.pos < total) return .running;
        // the key is whole: its Engine goes, the next key starts cold
        eng.destroy();
        self.eng = null;
        self.stats.peak = @max(self.stats.peak, self.key_peak);
        self.last_key_peak = self.key_peak;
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

/// The last FADE_MS of a slice, cos^2 down to 0 (the start untouched).
pub fn fadeTail(slice: []f32, rate: u32) void {
    fadeSpan(slice, 0, slice.len / 2, rate);
}

/// The same fade over ONE PIECE of a slice: `piece` holds the slice's
/// frames from `start` on, the slice is `total` frames long — each frame
/// that lies in the last FADE_MS gets the very gain `fadeTail` gives it.
pub fn fadeSpan(piece: []f32, start: u64, total: u64, rate: u32) void {
    const f: u64 = @min(@as(u64, rate) * FADE_MS / 1000, total);
    if (f == 0) return;
    const fade0 = total - f; // the slice's first faded frame
    const n: u64 = piece.len / 2;
    if (start + n <= fade0) return;
    var fr: u64 = if (start > fade0) start else fade0;
    while (fr < start + n) : (fr += 1) {
        const x = @as(f32, @floatFromInt(fr - fade0 + 1)) / @as(f32, @floatFromInt(f));
        const g = std.math.cos(x * std.math.pi / 2.0);
        const at: usize = @intCast(fr - start);
        piece[at * 2] *= g * g;
        piece[at * 2 + 1] *= g * g;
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
    // s175: past 1/1 the WHOLE NOTES, 2/1 .. 64/1, sixteen rows each
    try t.expectEqual(@as(u32, 48), Value.parse("3/1").?.rows());
    try t.expectEqualStrings("64/1", Value.parse("64/1").?.label());
    try t.expectEqual(Value.whole, Value.parse("1/1").?);
    try t.expectEqual(@as(?Value, null), Value.parse("65/1"));
    try t.expectEqual(@as(?Value, null), Value.parse("0/1"));
    try t.expect(!@as(Value, @enumFromInt(3)).valid());
    try t.expect(!@as(Value, @enumFromInt(17)).valid());
    // the walk: one step through the fractions, then a whole note a step,
    // railed at 64/1; `--` only where a TAIL may be none
    try t.expectEqual(Value.wholes(2), Value.whole.step(1, false));
    try t.expectEqual(Value.whole, Value.half.step(1, false));
    try t.expectEqual(Value.wholes(64), Value.wholes(64).step(1, false));
    try t.expectEqual(Value.sixteenth, Value.sixteenth.step(-1, false));
    try t.expectEqual(Value.none, Value.sixteenth.step(-1, true));
    // the coarse hand doubles and halves
    try t.expectEqual(Value.wholes(2), Value.whole.stepCoarse(1, false));
    try t.expectEqual(Value.wholes(6), Value.wholes(3).stepCoarse(1, false));
    try t.expectEqual(Value.wholes(64), Value.wholes(40).stepCoarse(1, false));
    try t.expectEqual(Value.wholes(2), Value.wholes(5).stepCoarse(-1, false));
    try t.expectEqual(Value.sixteenth, Value.sixteenth.stepCoarse(-1, false));
    try t.expectEqual(Value.none, Value.sixteenth.stepCoarse(-1, true));
    try t.expectEqual(Value.sixteenth, Value.none.stepCoarse(1, true));
    // the hour's rail, at any rate
    try t.expect(!tooLong(60, 3600 * 44100 / 60, 44100));
    try t.expect(tooLong(60, 3600 * 44100 / 60 + 1, 44100));
    // 44.1 kHz, speed 6, tempo 125: a tick is floor(882) = 882, a row 5292
    try t.expectEqual(@as(u64, 5292), rowFrames(44100, 6, 125));
    // a tick that does not divide truncates (s147's law)
    try t.expectEqual(@as(u64, 6 * 821), rowFrames(48000, 6, 146)); // 821.9 -> 821
}

test "sheet: the fade over pieces IS the fade over the whole slice (the job streams)" {
    var whole: [3000]f32 = undefined;
    for (&whole, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i % 97)) / 97.0 - 0.5;
    var parts = whole;
    fadeTail(&whole, 44100);
    // the slice in odd pieces (the job's calls never split a frame)
    var at: usize = 0;
    for ([_]usize{ 333, 600, 1, 400, 166 }) |frames| {
        fadeSpan(parts[at * 2 .. (at + frames) * 2], at, 1500, 44100);
        at += frames;
    }
    try t.expectEqual(@as(usize, 1500), at);
    try t.expectEqualSlices(f32, &whole, &parts);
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
