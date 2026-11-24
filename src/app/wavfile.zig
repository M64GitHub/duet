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
    const file = try std.fs.cwd().createFile(path, .{});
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
// swiwriter.zig — the `write` twins stayed.

pub fn writeItFile(gpa: std.mem.Allocator, mod: *const duet.it.format.Module, path: []const u8) !void {
    const bytes = try duet.it.writer.write(gpa, mod);
    defer gpa.free(bytes);
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes });
}

pub fn writeSwmFile(gpa: std.mem.Allocator, mod: *const duet.sid.swmod.SwModule, path: []const u8) !void {
    const bytes = try duet.sid.swwriter.write(gpa, mod);
    defer gpa.free(bytes);
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes });
}

pub fn writeSwiFile(gpa: std.mem.Allocator, inst: *const duet.sid.swinst.SwInstrument, path: []const u8) !void {
    const bytes = try duet.sid.swiwriter.write(gpa, inst);
    defer gpa.free(bytes);
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes });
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
test "the two sinks agree, and FileSink is the wav on disk" {
    const gpa = t.allocator;
    const m = try duet.it.format.Module.createSeeded(gpa, "sink-test");
    errdefer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0 * duet.it.format.MAX_CHANNELS + 0] = .{ .note = 61, .ins = 1 };
    const doc = try duet.Song.create(gpa);
    defer doc.destroy();
    doc.module = m;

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
