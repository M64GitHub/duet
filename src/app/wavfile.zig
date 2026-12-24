//! THE WAV FILE ROADS — the app's, not the library's (XXI.e THE I/O
//! PURGE, DESIGN-LIBDUET § 3: "the library does no I/O. none.").
//!
//! `duet.audio.wav` keeps what is BYTES — the reader, `Format`, the
//! PCM16 law `pcm16`, the 44-byte `header` — and lost what opens a
//! file: the streaming writer moved HERE, where the tracker's exports,
//! self-tests and bounce roads live. The library's bounce (`duet.
//! bounce.Job`) renders to a caller `Sink` now (`fn(ctx, []const f32)`)
//! — the two sinks a host provides are here: `FileSink` (the wav on
//! disk) and `MemSink` (a buffer the popup and the trace roads read
//! back). A wasm host would ship neither.

const std = @import("std");
const duet = @import("duet");
const wav = duet.audio.wav;
const bounce = duet.bounce;
const savefile = @import("savefile.zig");

// ------------------------------------------------------- the wav writer
// Moved verbatim from src/audio/wav.zig (the reader stayed): the same
// streaming stereo writer, placeholder header up front, sizes patched
// on finish. `writeStereo16` is it in one call — ONE conversion path,
// through `wav.pcm16`.

pub const StreamWriter = struct {
    file: std.fs.File,
    format: wav.Format,
    /// interleaved SAMPLES appended (frames * 2)
    samples: u64 = 0,

    pub fn append(self: *StreamWriter, interleaved: []const f32) !void {
        var buf: [4096]u8 = undefined;
        const bp: usize = self.format.bytesPerSample();
        var i: usize = 0;
        while (i < interleaved.len) {
            const n: usize = @min(@as(usize, buf.len / bp), interleaved.len - i);
            for (0..n) |j| {
                switch (self.format) {
                    .pcm16 => std.mem.writeInt(i16, buf[j * 2 ..][0..2], wav.pcm16(interleaved[i + j]), .little),
                    .float32 => std.mem.writeInt(
                        u32,
                        buf[j * 4 ..][0..4],
                        @bitCast(interleaved[i + j]),
                        .little,
                    ),
                }
            }
            try self.file.writeAll(buf[0 .. n * bp]);
            i += n;
        }
        self.samples += interleaved.len;
    }

    /// Raw i16 passthrough (the P## sample export, I.4d): the file's
    /// data block is BYTE-EXACT what the module holds. PCM16 only.
    pub fn appendRaw16(self: *StreamWriter, samples: []const i16) !void {
        std.debug.assert(self.format == .pcm16);
        var buf: [4096]u8 = undefined;
        var i: usize = 0;
        while (i < samples.len) {
            const n: usize = @min(@as(usize, buf.len / 2), samples.len - i);
            for (0..n) |j|
                std.mem.writeInt(i16, buf[j * 2 ..][0..2], samples[i + j], .little);
            try self.file.writeAll(buf[0 .. n * 2]);
            i += n;
        }
        self.samples += samples.len;
    }

    /// Patch the RIFF/data sizes and close — only now a valid WAV.
    pub fn finish(self: *StreamWriter) !void {
        return self.finishTail(&.{});
    }

    /// `finish` with whole chunks after `data` (XXXI: the sheet's `cue `
    /// points, `wav.cueChunk`) — the data chunk padded to a word first,
    /// the RIFF size counting them. An empty tail IS `finish`, byte for
    /// byte.
    pub fn finishTail(self: *StreamWriter, tail: []const u8) !void {
        const data_bytes: u32 = @intCast(self.samples * self.format.bytesPerSample());
        const pad: u32 = if (tail.len > 0) data_bytes & 1 else 0;
        if (pad != 0) try self.file.writeAll(&.{0});
        if (tail.len > 0) try self.file.writeAll(tail);
        var b4: [4]u8 = undefined;
        try self.file.seekTo(4);
        std.mem.writeInt(u32, &b4, 36 + data_bytes + pad + @as(u32, @intCast(tail.len)), .little);
        try self.file.writeAll(&b4);
        try self.file.seekTo(40);
        std.mem.writeInt(u32, &b4, data_bytes, .little);
        try self.file.writeAll(&b4);
        self.file.close();
        self.* = undefined;
    }

    /// Abort: close without patching. The caller deletes the path.
    pub fn discard(self: *StreamWriter) void {
        self.file.close();
        self.* = undefined;
    }
};

pub fn streamBegin(path: []const u8, rate: u32, format: wav.Format, channels: u8) !StreamWriter {
    return streamInto(try std.fs.cwd().createFile(path, .{}), rate, format, channels);
}

/// ... into an open file, which is the writer's from here.
pub fn streamInto(file: std.fs.File, rate: u32, format: wav.Format, channels: u8) !StreamWriter {
    errdefer file.close();
    try file.writeAll(&wav.header(rate, format, channels, 0)); // sizes patched on finish
    return .{ .file = file, .format = format };
}

pub fn writeStereo16(path: []const u8, rate: u32, interleaved: []const f32) !void {
    var w = try streamBegin(path, rate, .pcm16, 2);
    errdefer w.discard();
    try w.append(interleaved);
    try w.finish();
}

// -------------------------------------------------------- the two sinks
// The library's bounce Job hands post-fade f32 chunks to a `Sink`
// callback (DESIGN-LIBDUET § 4.3). The tracker's two:

/// The wav on disk. Hold it by a STABLE address once `sink()` is taken
/// (the Job's spec points here) — a local `var`, or a heap field (the
/// export popup's `ExportRun`). `finish` on success, `abort` on ESC or
/// error — an aborted bounce leaves nothing behind (M18's receipt
/// culture).
pub const FileSink = struct {
    w: StreamWriter,
    path: []const u8,

    pub fn begin(path: []const u8, rate: u32, format: wav.Format, channels: u8) !FileSink {
        return .{ .w = try streamBegin(path, rate, format, channels), .path = path };
    }

    fn writeCb(ctx: *anyopaque, s: []const f32) anyerror!void {
        const self: *FileSink = @ptrCast(@alignCast(ctx));
        try self.w.append(s);
    }

    pub fn sink(self: *FileSink) bounce.Sink {
        return .{ .ctx = self, .write = writeCb };
    }

    pub fn finish(self: *FileSink) !void {
        try self.w.finish();
    }

    pub fn abort(self: *FileSink) void {
        self.w.discard();
        std.fs.cwd().deleteFile(self.path) catch {};
    }
};

/// A buffer the caller reads back (the block bounce's preview, the
/// trace roads' throwaway render). Same stable-address rule.
pub const MemSink = struct {
    data: std.ArrayList(f32) = .{},
    gpa: std.mem.Allocator,

    fn writeCb(ctx: *anyopaque, s: []const f32) anyerror!void {
        const self: *MemSink = @ptrCast(@alignCast(ctx));
        try self.data.appendSlice(self.gpa, s);
    }

    pub fn sink(self: *MemSink) bounce.Sink {
        return .{ .ctx = self, .write = writeCb };
    }

    pub fn items(self: *const MemSink) []const f32 {
        return self.data.items;
    }

    pub fn deinit(self: *MemSink) void {
        self.data.deinit(self.gpa);
    }
};

// ------------------------------------------------------ the file's level
// ultimon's ask (s178): `--render --normalize` and `--gain <dB>`. The
// family alignment (SETTLED § THE LEVEL LAW) puts one full SID voice near
// -14.5 dBFS, which is headroom for a mix of chips, synths and IT channels;
// a lone .swm has nothing to mix and comes out ~13 dB under a SID player.
// These change the FILE, never the mix: one gain, in float, in front of the
// PCM16 law, so the 16-bit noise floor does not rise with it.

/// NORMALIZE's target, −1 dBFS linear: the wav sheet's and the render's,
/// one constant (wavsheet.NORM_TARGET is this).
pub const NORM_TARGET: f32 = 0.891;

/// What multiplies a render's file.
pub const Level = union(enum) {
    /// the file as the mix made it: gain 1, byte-identical (x * 1.0 is x)
    none,
    /// the mix's peak lands at −1 dBFS: a first pass measures the peak, the
    /// second renders through the gain (a render is a pure function of the
    /// document, so the second pass's peak is the first's times the gain)
    normalize,
    /// a fixed offset in dB, the same for every file
    gain_db: f32,

    /// The gain for a render whose file peak a first pass measured (post-
    /// fade, pre-gain); `peak` is read only when normalizing. A silent
    /// render keeps 1.
    pub fn gain(self: Level, peak: f32) f32 {
        return switch (self) {
            .none => 1,
            .normalize => if (peak > 1e-9) NORM_TARGET / peak else 1,
            .gain_db => |db| @floatCast(std.math.pow(f64, 10.0, @as(f64, db) / 20.0)),
        };
    }
};

/// A gain in front of another sink: each chunk times `gain`, in float,
/// BEFORE the inner sink quantizes it. The receipt's numbers are measured
/// HERE, on what the file holds: the peak, the samples past full scale,
/// and the RMS over every sample of both channels.
pub const GainSink = struct {
    inner: bounce.Sink,
    gain: f32 = 1,
    peak: f32 = 0,
    clips: u64 = 0,
    sum_sq: f64 = 0,
    samples: u64 = 0,
    // small on purpose: the struct stays under the 4 KB in-place line
    buf: [512]f32 = undefined,

    fn writeCb(ctx: *anyopaque, s: []const f32) anyerror!void {
        const self: *GainSink = @ptrCast(@alignCast(ctx));
        var i: usize = 0;
        while (i < s.len) {
            const n: usize = @min(@as(usize, self.buf.len), s.len - i);
            for (0..n) |j| {
                const v = s[i + j] * self.gain;
                self.buf[j] = v;
                const a = @abs(v);
                if (a > self.peak) self.peak = a;
                if (a > 1.0) self.clips += 1;
                self.sum_sq += @as(f64, v) * @as(f64, v);
            }
            try self.inner.write(self.inner.ctx, self.buf[0..n]);
            i += n;
        }
        self.samples += s.len;
    }

    pub fn sink(self: *GainSink) bounce.Sink {
        return .{ .ctx = self, .write = writeCb };
    }

    /// Linear RMS over every sample written (both channels, one sum); 0
    /// for an empty file.
    pub fn rms(self: *const GainSink) f32 {
        if (self.samples == 0) return 0;
        return @floatCast(@sqrt(self.sum_sq / @as(f64, @floatFromInt(self.samples))));
    }
};

// --------------------------------------------------------- the names
// The bounce never overwrites (M18): the app owns the collision policy
// too, because it touches the filesystem (`access`). Moved from
// bounce.zig with its test.

/// If `path` exists, find the first free "-2", "-3", ... spelling
/// (before the extension; a dir just gets the suffix).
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

// ------------------------------------------------------ the file writers
// The three format writers return BYTES (the library's law); the app
// puts them on disk. Moved from it/writer.zig, swwriter.zig,
// swiwriter.zig — the `write` twins stayed. An old file goes only when the
// new one is complete (savefile.zig).

pub fn writeItFile(gpa: std.mem.Allocator, mod: *const duet.it.format.Module, path: []const u8) !void {
    const bytes = try duet.it.writer.write(gpa, mod);
    defer gpa.free(bytes);
    try savefile.one(gpa, path, bytes);
}

pub fn writeSwmFile(gpa: std.mem.Allocator, mod: *const duet.sid.swmod.SwModule, path: []const u8) !void {
    const bytes = try duet.sid.swwriter.write(gpa, mod);
    defer gpa.free(bytes);
    try savefile.one(gpa, path, bytes);
}

pub fn writeSwiFile(gpa: std.mem.Allocator, inst: *const duet.sid.swinst.SwInstrument, path: []const u8) !void {
    const bytes = try duet.sid.swiwriter.write(gpa, inst);
    defer gpa.free(bytes);
    try savefile.one(gpa, path, bytes);
}

// --------------------------------------------------------------- tests
// The wav writer's and uniquePath's pins, moved with the code (the
// reader's stayed in wav.zig). This root is src/app/tests.zig's.

const t = std.testing;

test "stream writer: byte-identical to writeStereo16, split appends" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pa = try std.fs.path.join(gpa, &.{ root, "a.wav" });
    defer gpa.free(pa);
    const pb = try std.fs.path.join(gpa, &.{ root, "b.wav" });
    defer gpa.free(pb);
    const samples = [_]f32{ 0.5, -0.5, 1.5, -2.0, 0.0, 1.0, -1.0, 0.25, 0.125, -0.75 };
    try writeStereo16(pa, 48000, &samples);
    var w = try streamBegin(pb, 48000, .pcm16, 2);
    try w.append(samples[0..3]); // deliberately odd split
    try w.append(samples[3..]);
    try w.finish();
    const a = try std.fs.cwd().readFileAlloc(gpa, pa, 1 << 20);
    defer gpa.free(a);
    const b = try std.fs.cwd().readFileAlloc(gpa, pb, 1 << 20);
    defer gpa.free(b);
    try t.expectEqualSlices(u8, a, b);
}

test "stream writer: float32 round-trips through the reader, sizes patched" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pf = try std.fs.path.join(gpa, &.{ root, "f.wav" });
    defer gpa.free(pf);
    const samples = [_]f32{ 0.5, -0.25, 1.0, -1.0 };
    var w = try streamBegin(pf, 48000, .float32, 2);
    try w.append(&samples);
    try w.finish();
    const bytes = try std.fs.cwd().readFileAlloc(gpa, pf, 1 << 20);
    defer gpa.free(bytes);
    try t.expectEqual(@as(u32, 36 + 16), std.mem.readInt(u32, bytes[4..8], .little));
    try t.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[40..44], .little));
    var pcm = try wav.read(gpa, bytes);
    defer pcm.deinit(gpa);
    try t.expectEqual(@as(u32, 48000), pcm.rate);
    try t.expectEqual(@as(u8, 2), pcm.channels);
    try t.expectEqualSlices(i16, &.{ 16383, -8191, 32767, -32767 }, pcm.frames);
}

test "stream writer: mono raw16 is byte-exact through the reader" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pm = try std.fs.path.join(gpa, &.{ root, "m.wav" });
    defer gpa.free(pm);
    const pcm = [_]i16{ 0, 1000, -32768, 32767, -1 };
    var w = try streamBegin(pm, 8363, .pcm16, 1);
    try w.appendRaw16(&pcm);
    try w.finish();
    const bytes = try std.fs.cwd().readFileAlloc(gpa, pm, 1 << 20);
    defer gpa.free(bytes);
    var out = try wav.read(gpa, bytes);
    defer out.deinit(gpa);
    try t.expectEqualSlices(i16, &pcm, out.frames);
}

test "uniquePath: the first spelling is kept, collisions count up" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const p0 = try std.fs.path.join(gpa, &.{ root, "song.wav" });
    defer gpa.free(p0);
    try t.expectEqualStrings(p0, try uniquePath(&buf, p0));
    try std.fs.cwd().writeFile(.{ .sub_path = p0, .data = "x" });
    const q1 = try uniquePath(&buf, p0);
    try t.expect(std.mem.endsWith(u8, q1, "song-2.wav"));
    try std.fs.cwd().writeFile(.{ .sub_path = q1, .data = "x" });
    const q2 = try uniquePath(&buf2, p0);
    try t.expect(std.mem.endsWith(u8, q2, "song-3.wav"));
    const d0 = try std.fs.path.join(gpa, &.{ root, "song-stems" });
    defer gpa.free(d0);
    try std.fs.cwd().makeDir(d0);
    const du = try uniquePath(&buf, d0);
    try t.expect(std.mem.endsWith(u8, du, "song-stems-2"));
}

// The bounce Job renders to a MemSink and a FileSink to the same
// samples (the sink is a pure conduit) — and the FileSink's wav is
// what writeStereo16 would write.
/// One square-wave note on channel 1: the sink tests' song.
fn beepSong(gpa: std.mem.Allocator) !*duet.Song {
    const m = try duet.it.format.Module.createSeeded(gpa, "sink-test");
    errdefer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0 * duet.it.format.MAX_CHANNELS + 0] = .{ .note = 61, .ins = 1 };
    const doc = try duet.Song.create(gpa);
    doc.module = m;
    return doc;
}

test "the two sinks agree, and FileSink is the wav on disk" {
    const gpa = t.allocator;
    const doc = try beepSong(gpa);
    defer doc.destroy();

    var mem = MemSink{ .gpa = gpa };
    defer mem.deinit();
    const job = try bounce.Job.create(gpa, .{ .sample_rate = 48000, .max_frames = 4000, .song = doc, .sink = mem.sink() });
    defer job.destroy();
    _ = try job.runToEnd();
    try t.expectEqual(@as(usize, 8000), mem.items().len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pf = try std.fs.path.join(gpa, &.{ root, "s.wav" });
    defer gpa.free(pf);
    var fs = try FileSink.begin(pf, 48000, .pcm16, 2);
    const job2 = try bounce.Job.create(gpa, .{ .sample_rate = 48000, .max_frames = 4000, .song = doc, .sink = fs.sink() });
    defer job2.destroy();
    _ = try job2.runToEnd();
    try fs.finish();

    const pref = try std.fs.path.join(gpa, &.{ root, "ref.wav" });
    defer gpa.free(pref);
    try writeStereo16(pref, 48000, mem.items());
    const a = try std.fs.cwd().readFileAlloc(gpa, pf, 1 << 20);
    defer gpa.free(a);
    const b = try std.fs.cwd().readFileAlloc(gpa, pref, 1 << 20);
    defer gpa.free(b);
    try t.expectEqualSlices(u8, a, b);
}

// s178, --render's level: gain 1 is the samples untouched (the default
// render stays byte-identical through the sink), a gain is the samples
// times it, and the receipt (peak, clips, RMS) is measured on the result.
test "the file's level: gain 1 passes the samples untouched, a gain scales them, the receipt is the file's" {
    const gpa = t.allocator;
    var src: [1500]f32 = undefined; // three of the sink's pieces, the last short
    for (&src, 0..) |*s, i| s.* = @as(f32, @floatFromInt(@as(i32, @intCast(i % 200)) - 100)) / 160.0;

    for ([_]f32{ 1, 2 }) |g| {
        var mem = MemSink{ .gpa = gpa };
        defer mem.deinit();
        var gs = GainSink{ .inner = mem.sink(), .gain = g };
        const sk = gs.sink();
        try sk.write(sk.ctx, src[0..7]); // an odd split
        try sk.write(sk.ctx, src[7..]);
        var peak: f32 = 0;
        var clips: u64 = 0;
        var sq: f64 = 0;
        for (src, mem.items()) |x, y| {
            try t.expectEqual(x * g, y); // exact: one multiply, in float
            peak = @max(peak, @abs(x * g));
            if (@abs(x * g) > 1.0) clips += 1;
            sq += @as(f64, x * g) * @as(f64, x * g);
        }
        try t.expectEqual(src.len, mem.items().len);
        try t.expectEqual(peak, gs.peak);
        try t.expectEqual(clips, gs.clips);
        try t.expectEqual(@as(u64, src.len), gs.samples);
        try t.expectApproxEqAbs(@as(f32, @floatCast(@sqrt(sq / src.len))), gs.rms(), 1e-6);
        if (g == 1) {
            try t.expectEqualSlices(f32, &src, mem.items());
            try t.expectEqual(@as(u64, 0), gs.clips);
        } else try t.expect(gs.clips > 0); // 0.625 x 2 is past full scale
    }

    const none: Level = .none;
    const norm: Level = .normalize;
    try t.expectEqual(@as(f32, 1), none.gain(0.3));
    try t.expectEqual(NORM_TARGET / 0.25, norm.gain(0.25));
    try t.expectEqual(@as(f32, 1), norm.gain(0)); // a silent render keeps 1
    try t.expectEqual(@as(f32, 1), (Level{ .gain_db = 0 }).gain(0));
    try t.expectApproxEqAbs(@as(f32, 10), (Level{ .gain_db = 20 }).gain(0), 1e-5);
    try t.expectApproxEqAbs(@as(f32, 0.5), (Level{ .gain_db = -6.0206 }).gain(0), 1e-4);
}

// s178, --normalize's premise: a render is a pure function of the
// document, so the second pass through the gain peaks at EXACTLY the first
// pass's peak times the gain (rounding is monotonic), which is -1 dBFS.
// The CLI refuses to write the file if this ever fails to hold.
test "--normalize's two passes: the second peaks at the first's peak times the gain, at -1 dBFS" {
    const gpa = t.allocator;
    const doc = try beepSong(gpa);
    defer doc.destroy();
    for ([_]u32{ 48000, 44100 }) |rate| {
        const j1 = try bounce.Job.create(gpa, .{ .sample_rate = rate, .max_frames = 4000, .song = doc });
        defer j1.destroy();
        const p1 = (try j1.runToEnd()).peak;
        try t.expect(p1 > 0.01 and p1 < NORM_TARGET); // the beep is quiet: the gain lifts it

        const lv: Level = .normalize;
        const g = lv.gain(p1);
        var mem = MemSink{ .gpa = gpa };
        defer mem.deinit();
        var gs = GainSink{ .inner = mem.sink(), .gain = g };
        const j2 = try bounce.Job.create(gpa, .{ .sample_rate = rate, .max_frames = 4000, .song = doc, .sink = gs.sink() });
        defer j2.destroy();
        const st2 = try j2.runToEnd();
        try t.expectEqual(p1, st2.peak); // the job measures before the gain
        try t.expectEqual(p1 * g, gs.peak);
        try t.expectApproxEqAbs(NORM_TARGET, gs.peak, 1e-6);
        try t.expectEqual(@as(usize, 8000), mem.items().len);
    }
}
