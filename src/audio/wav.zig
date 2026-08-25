//! Minimal WAV I/O — the 16-bit stereo writer for --render golden
//! comparisons, and the sample-import reader (M9 authoring): RIFF/WAVE
//! PCM 8/16/24/32-bit + float32, mono/stereo, any rate, converted once
//! to the module's native interleaved i16.

const std = @import("std");

pub const WavPcm = struct {
    rate: u32,
    channels: u8, // 1 or 2
    /// interleaved, len = frames * channels
    frames: []i16,

    pub fn deinit(self: *WavPcm, gpa: std.mem.Allocator) void {
        gpa.free(self.frames);
        self.* = undefined;
    }
};

pub const ReadError = error{
    NotAWavFile,
    UnsupportedFormat, // compressed / exotic bit depths
    UnsupportedChannels, // more than stereo
    Corrupt,
    OutOfMemory,
};

const FMT_PCM: u16 = 1;
const FMT_FLOAT: u16 = 3;
const FMT_EXTENSIBLE: u16 = 0xFFFE;

pub fn read(gpa: std.mem.Allocator, bytes: []const u8) ReadError!WavPcm {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or
        !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotAWavFile;

    var fmt_tag: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    var data: ?[]const u8 = null;

    var off: usize = 12;
    while (off + 8 <= bytes.len) {
        const id = bytes[off .. off + 4];
        const size: usize = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        const body_start = off + 8;
        const body_end = @min(body_start + size, bytes.len); // tolerate liars
        const body = bytes[body_start..body_end];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.Corrupt;
            fmt_tag = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            if (fmt_tag == FMT_EXTENSIBLE) {
                // sub-format GUID leads with the real format code
                if (body.len < 26) return error.Corrupt;
                fmt_tag = std.mem.readInt(u16, body[24..26], .little);
            }
        } else if (std.mem.eql(u8, id, "data")) {
            data = body;
        }
        off = body_start + size + (size & 1); // chunks are word-aligned
    }

    const pcm = data orelse return error.Corrupt;
    if (rate == 0 or channels == 0) return error.Corrupt;
    if (channels > 2) return error.UnsupportedChannels;
    const bytes_per: usize = switch (fmt_tag) {
        FMT_PCM => switch (bits) {
            8, 16, 24, 32 => bits / 8,
            else => return error.UnsupportedFormat,
        },
        FMT_FLOAT => switch (bits) {
            32 => 4,
            else => return error.UnsupportedFormat,
        },
        else => return error.UnsupportedFormat,
    };

    const block = bytes_per * channels;
    const nframes = pcm.len / block; // truncate to whole frames
    if (nframes == 0) return error.Corrupt;
    if (nframes > 64 << 20) return error.Corrupt; // the loader's frame cap

    const out = try gpa.alloc(i16, nframes * channels);
    errdefer gpa.free(out);
    for (out, 0..) |*dst, i| {
        const p = pcm[i * bytes_per ..];
        dst.* = switch (fmt_tag) {
            FMT_PCM => switch (bits) {
                8 => (@as(i16, p[0]) - 128) << 8,
                16 => std.mem.readInt(i16, p[0..2], .little),
                24 => std.mem.readInt(i16, p[1..3], .little),
                32 => @intCast(std.mem.readInt(i32, p[0..4], .little) >> 16),
                else => unreachable,
            },
            FMT_FLOAT => blk: {
                const f: f32 = @bitCast(std.mem.readInt(u32, p[0..4], .little));
                const s = std.math.clamp(f, -1.0, 1.0);
                break :blk @intFromFloat(s * 32767.0);
            },
            else => unreachable,
        };
    }
    return .{ .rate = rate, .channels = @intCast(channels), .frames = out };
}

/// The two shapes a bounce can leave in (M18). The engine runs one
/// rate (48 kHz); the format is the only knob the writer owns.
pub const Format = enum {
    pcm16,
    float32,

    fn tag(self: Format) u16 {
        return switch (self) {
            .pcm16 => FMT_PCM,
            .float32 => FMT_FLOAT,
        };
    }
    fn bytesPerSample(self: Format) u32 {
        return switch (self) {
            .pcm16 => 2,
            .float32 => 4,
        };
    }
};

/// Streaming stereo writer (M18 THE BOUNCE): placeholder header up
/// front, chunks as they come, sizes patched on finish() — no
/// whole-song f32 accumulator, and an aborted bounce just discards
/// and deletes (the file is not a valid WAV until finish() runs).
/// Both formats keep the minimal 44-byte header (float without a
/// fact chunk — every reader we care about, our own included,
/// accepts it). writeStereo16 is this writer in one call, so there
/// is exactly ONE conversion path.
pub const StreamWriter = struct {
    file: std.fs.File,
    format: Format,
    /// interleaved SAMPLES appended (frames * 2)
    samples: u64 = 0,

    pub fn append(self: *StreamWriter, interleaved: []const f32) !void {
        var buf: [4096]u8 = undefined;
        const bp: usize = self.format.bytesPerSample();
        var i: usize = 0;
        while (i < interleaved.len) {
            // @as(usize, ...) matters: @min with a comptime bound
            // range-narrows the result type, and `n * bp` then wraps
            const n: usize = @min(@as(usize, buf.len / bp), interleaved.len - i);
            for (0..n) |j| {
                switch (self.format) {
                    .pcm16 => std.mem.writeInt(i16, buf[j * 2 ..][0..2], pcm16(interleaved[i + j]), .little),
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
    /// data block is BYTE-EXACT what the module holds — no f32 detour,
    /// no clamp asymmetry. PCM16 only.
    pub fn appendRaw16(self: *StreamWriter, samples: []const i16) !void {
        std.debug.assert(self.format == .pcm16);
        var buf: [4096]u8 = undefined;
        var i: usize = 0;
        while (i < samples.len) {
            // @as(usize, ...): the resident @min-narrowing gotcha
            const n: usize = @min(@as(usize, buf.len / 2), samples.len - i);
            for (0..n) |j|
                std.mem.writeInt(i16, buf[j * 2 ..][0..2], samples[i + j], .little);
            try self.file.writeAll(buf[0 .. n * 2]);
            i += n;
        }
        self.samples += samples.len;
    }

    /// Patch the RIFF/data sizes and close — only now is the file a
    /// valid WAV.
    pub fn finish(self: *StreamWriter) !void {
        const data_bytes: u32 = @intCast(self.samples * self.format.bytesPerSample());
        var b4: [4]u8 = undefined;
        try self.file.seekTo(4);
        std.mem.writeInt(u32, &b4, 36 + data_bytes, .little);
        try self.file.writeAll(&b4);
        try self.file.seekTo(40);
        std.mem.writeInt(u32, &b4, data_bytes, .little);
        try self.file.writeAll(&b4);
        self.file.close();
        self.* = undefined;
    }

    /// Abort: close without patching. The caller deletes the path —
    /// the writer never owns it.
    pub fn discard(self: *StreamWriter) void {
        self.file.close();
        self.* = undefined;
    }
};

pub fn streamBegin(path: []const u8, rate: u32, format: Format, channels: u8) !StreamWriter {
    const file = try std.fs.cwd().createFile(path, .{});
    errdefer file.close();
    const hdr = header(rate, format, channels, 0); // sizes patched on finish
    try file.writeAll(&hdr);
    return .{ .file = file, .format = format };
}

/// THE PCM16 LAW: what a 16-bit bounce holds for a float sample — clamp
/// to [-1, 1], scale by 32767, truncate toward zero. ONE conversion for
/// every road that leaves as 16-bit: the stream writer, the block
/// bounce's preview and the C ABI's `duet_engine_render_s16` (XXI.e),
/// so a wav written by any of them is byte-identical to any other.
pub fn pcm16(v: f32) i16 {
    const s = std.math.clamp(v, -1.0, 1.0);
    return @intFromFloat(s * 32767.0);
}

/// The minimal 44-byte RIFF/WAVE header (no fact chunk for float —
/// every reader we care about, our own included, accepts it), with
/// `data_bytes` as the payload size: 0 for a stream whose sizes are
/// patched at offsets 4 (36 + data) and 40 (data) when it finishes.
/// Bytes out: the app's file writer and the examples' own wav roads
/// (examples/zigplay.zig; examples/cplay.c spells the same 44 in C).
pub fn header(rate: u32, format: Format, channels: u8, data_bytes: u32) [44]u8 {
    const bp = format.bytesPerSample();
    const ch: u32 = channels;
    var h: [44]u8 = undefined;
    @memcpy(h[0..4], "RIFF");
    std.mem.writeInt(u32, h[4..8], 36 + data_bytes, .little);
    @memcpy(h[8..12], "WAVE");
    @memcpy(h[12..16], "fmt ");
    std.mem.writeInt(u32, h[16..20], 16, .little);
    std.mem.writeInt(u16, h[20..22], format.tag(), .little);
    std.mem.writeInt(u16, h[22..24], channels, .little);
    std.mem.writeInt(u32, h[24..28], rate, .little);
    std.mem.writeInt(u32, h[28..32], rate * ch * bp, .little); // byte rate
    std.mem.writeInt(u16, h[32..34], @intCast(ch * bp), .little); // block align
    std.mem.writeInt(u16, h[34..36], @intCast(bp * 8), .little); // bits
    @memcpy(h[36..40], "data");
    std.mem.writeInt(u32, h[40..44], data_bytes, .little);
    return h;
}

pub fn writeStereo16(path: []const u8, rate: u32, interleaved: []const f32) !void {
    var w = try streamBegin(path, rate, .pcm16, 2);
    errdefer w.discard();
    try w.append(interleaved);
    try w.finish();
}

// ------------------------------------------------------------- tests

fn testBlob(
    gpa: std.mem.Allocator,
    fmt_tag: u16,
    channels: u16,
    rate: u32,
    bits: u16,
    payload: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);
    const w = out.writer(gpa);
    try w.writeAll("RIFF");
    try w.writeInt(u32, @intCast(4 + 24 + 8 + payload.len), .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, fmt_tag, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * channels * bits / 8, .little);
    try w.writeInt(u16, @intCast(channels * bits / 8), .little);
    try w.writeInt(u16, bits, .little);
    try w.writeAll("data");
    try w.writeInt(u32, @intCast(payload.len), .little);
    try w.writeAll(payload);
    return out.toOwnedSlice(gpa);
}

test "wav reader: 16-bit mono PCM" {
    const gpa = std.testing.allocator;
    var payload: [6]u8 = undefined;
    std.mem.writeInt(i16, payload[0..2], 1000, .little);
    std.mem.writeInt(i16, payload[2..4], -32768, .little);
    std.mem.writeInt(i16, payload[4..6], 32767, .little);
    const blob = try testBlob(gpa, 1, 1, 44100, 16, &payload);
    defer gpa.free(blob);
    var pcm = try read(gpa, blob);
    defer pcm.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 44100), pcm.rate);
    try std.testing.expectEqual(@as(u8, 1), pcm.channels);
    try std.testing.expectEqualSlices(i16, &.{ 1000, -32768, 32767 }, pcm.frames);
}

test "wav reader: 8-bit stereo widens and keeps interleave" {
    const gpa = std.testing.allocator;
    // frames: L=0x80(center=0) R=0xFF(max), L=0x00(min) R=0x81
    const payload = [_]u8{ 0x80, 0xFF, 0x00, 0x81 };
    const blob = try testBlob(gpa, 1, 2, 22050, 8, &payload);
    defer gpa.free(blob);
    var pcm = try read(gpa, blob);
    defer pcm.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), pcm.channels);
    try std.testing.expectEqualSlices(
        i16,
        &.{ 0, 127 << 8, -128 << 8, 1 << 8 },
        pcm.frames,
    );
}

test "wav reader: float32 clamps to i16" {
    const gpa = std.testing.allocator;
    var payload: [12]u8 = undefined;
    std.mem.writeInt(u32, payload[0..4], @bitCast(@as(f32, 0.5)), .little);
    std.mem.writeInt(u32, payload[4..8], @bitCast(@as(f32, -2.0)), .little);
    std.mem.writeInt(u32, payload[8..12], @bitCast(@as(f32, 1.0)), .little);
    const blob = try testBlob(gpa, 3, 1, 48000, 32, &payload);
    defer gpa.free(blob);
    var pcm = try read(gpa, blob);
    defer pcm.deinit(gpa);
    try std.testing.expectEqual(@as(i16, 16383), pcm.frames[0]);
    try std.testing.expectEqual(@as(i16, -32767), pcm.frames[1]);
    try std.testing.expectEqual(@as(i16, 32767), pcm.frames[2]);
}

test "wav reader: 24-bit takes the top 16" {
    const gpa = std.testing.allocator;
    // 0x123456 little-endian -> top 16 = 0x1234
    const payload = [_]u8{ 0x56, 0x34, 0x12 };
    const blob = try testBlob(gpa, 1, 1, 48000, 24, &payload);
    defer gpa.free(blob);
    var pcm = try read(gpa, blob);
    defer pcm.deinit(gpa);
    try std.testing.expectEqual(@as(i16, 0x1234), pcm.frames[0]);
}

test "stream writer: byte-identical to writeStereo16, split appends" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pa = try std.fs.path.join(gpa, &.{ root, "a.wav" });
    defer gpa.free(pa);
    const pb = try std.fs.path.join(gpa, &.{ root, "b.wav" });
    defer gpa.free(pb);

    // clipping, negative, and boundary values on purpose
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
    try std.testing.expectEqualSlices(u8, a, b);
}

test "stream writer: float32 round-trips through read, sizes patched" {
    const gpa = std.testing.allocator;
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
    // patched sizes: RIFF = 36 + data, data = samples * 4
    try std.testing.expectEqual(
        @as(u32, 36 + 16),
        std.mem.readInt(u32, bytes[4..8], .little),
    );
    try std.testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[40..44], .little));

    var pcm = try read(gpa, bytes);
    defer pcm.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 48000), pcm.rate);
    try std.testing.expectEqual(@as(u8, 2), pcm.channels);
    try std.testing.expectEqualSlices(
        i16,
        &.{ 16383, -8191, 32767, -32767 },
        pcm.frames,
    );
}

test "stream writer: mono raw16 is byte-exact through the reader" {
    const gpa = std.testing.allocator;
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
    var back = try read(gpa, bytes);
    defer back.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8363), back.rate);
    try std.testing.expectEqual(@as(u8, 1), back.channels);
    try std.testing.expectEqualSlices(i16, &pcm, back.frames);
}

test "wav reader: rejections" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotAWavFile, read(gpa, "RIFX....WAVE"));
    const three_ch = try testBlob(gpa, 1, 3, 44100, 16, &(.{0} ** 6));
    defer gpa.free(three_ch);
    try std.testing.expectError(error.UnsupportedChannels, read(gpa, three_ch));
    const adpcm = try testBlob(gpa, 2, 1, 44100, 4, &(.{0} ** 4));
    defer gpa.free(adpcm);
    try std.testing.expectError(error.UnsupportedFormat, read(gpa, adpcm));
}
