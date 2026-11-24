//! WAV, the BYTES half (XXI.e THE I/O PURGE — the library does no I/O):
//! the sample-import reader (M9 authoring: RIFF/WAVE PCM 8/16/24/32-bit
//! + float32, mono/stereo, any rate, converted once to the module's
//! native interleaved i16), the output `Format`, the PCM16 conversion
//! law `pcm16` and the 44-byte `header` as a value. The streaming
//! WRITER that opens a file moved to the app (src/app/wavfile.zig) with
//! `writeStereo16` and the bounce's sinks — a wasm host ships none of
//! it. `header`/`pcm16` are shared so a wav the app writes is
//! byte-identical however it is written.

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
    pub fn bytesPerSample(self: Format) u32 {
        return switch (self) {
            .pcm16 => 2,
            .float32 => 4,
        };
    }
};

/// THE PCM16 LAW: what a 16-bit bounce holds for a float sample — clamp
/// to [-1, 1], scale by 32767, truncate toward zero. ONE conversion for
/// every road that leaves as 16-bit (the app's stream writer, the block
/// bounce's preview, the C ABI's `duet_engine_render_s16`), so a wav is
/// byte-identical however it was written.
pub fn pcm16(v: f32) i16 {
    const s = std.math.clamp(v, -1.0, 1.0);
    return @intFromFloat(s * 32767.0);
}

/// The minimal 44-byte RIFF/WAVE header (no fact chunk for float —
/// every reader we care about, our own included, accepts it), with
/// `data_bytes` as the payload size: 0 for a stream whose sizes are
/// patched at offsets 4 (36 + data) and 40 (data) when it finishes.
/// Bytes out: the app's file writer and the examples' own wav roads.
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

// ------------------------------------------------- XXXI THE CUE POINTS
//
// A sampler's SLICE MARKERS (the Dirtywave M8: "markers that are stored
// within the wav file", up to 128 — plans/XXXI.md § THE M8'S SLICE
// MARKERS quotes the sources): a RIFF `cue ` chunk after `data`, one
// 24-byte point per slice start. The shape is DigiChain's, the tool the
// M8 is reported to read — `dwName` the index from 0, `dwPosition` 0,
// `fccChunk` "data", `dwChunkStart` 0, `dwBlockStart` 0, `dwSampleOffset`
// the slice's first FRAME — and no `LIST`/`adtl` labels, no `smpl` loop.
// Bytes only: the app appends them (`wavfile.StreamWriter.finishTail`).

/// The bytes a `cue ` chunk of `n` points takes, header included.
pub fn cueChunkLen(n: usize) usize {
    return 12 + 24 * n;
}

/// Write the chunk for `frames` (each a point's first frame) into `out`
/// (`cueChunkLen(frames.len)` long); returns the written slice.
pub fn cueChunk(out: []u8, frames: []const u32) []u8 {
    const len = cueChunkLen(frames.len);
    std.debug.assert(out.len >= len);
    @memcpy(out[0..4], "cue ");
    std.mem.writeInt(u32, out[4..8], @intCast(len - 8), .little);
    std.mem.writeInt(u32, out[8..12], @intCast(frames.len), .little);
    for (frames, 0..) |f, i| {
        const pt = out[12 + 24 * i ..][0..24];
        std.mem.writeInt(u32, pt[0..4], @intCast(i), .little); // dwName
        std.mem.writeInt(u32, pt[4..8], 0, .little); // dwPosition
        @memcpy(pt[8..12], "data"); // fccChunk
        std.mem.writeInt(u32, pt[12..16], 0, .little); // dwChunkStart
        std.mem.writeInt(u32, pt[16..20], 0, .little); // dwBlockStart
        std.mem.writeInt(u32, pt[20..24], f, .little); // dwSampleOffset
    }
    return out[0..len];
}

/// The cue points' frames in a whole wav file (`dwSampleOffset`, in the
/// file's order), up to `out.len`; returns how many there are (0 = no
/// `cue ` chunk). The reader's own chunk walk, one chunk over.
pub fn cuePoints(bytes: []const u8, out: []u32) usize {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF")) return 0;
    var off: usize = 12;
    while (off + 8 <= bytes.len) {
        const size: usize = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        const body = bytes[off + 8 .. @min(off + 8 + size, bytes.len)];
        if (std.mem.eql(u8, bytes[off .. off + 4], "cue ") and body.len >= 4) {
            const n = std.mem.readInt(u32, body[0..4], .little);
            var got: usize = 0;
            while (got < n and 4 + 24 * (got + 1) <= body.len) : (got += 1) {
                if (got < out.len)
                    out[got] = std.mem.readInt(u32, body[4 + 24 * got + 20 ..][0..4], .little);
            }
            return got;
        }
        off += 8 + size + (size & 1);
    }
    return 0;
}

// ------------------------------------------------------------- tests

test "wav: the cue chunk - DigiChain's shape, and the reader finds it past data" {
    const gpa = std.testing.allocator;
    var cb: [12 + 24 * 3]u8 = undefined;
    const cue = cueChunk(&cb, &.{ 0, 100, 200 });
    try std.testing.expectEqual(cueChunkLen(3), cue.len);
    try std.testing.expectEqualStrings("cue ", cue[0..4]);
    try std.testing.expectEqual(@as(u32, 4 + 72), std.mem.readInt(u32, cue[4..8], .little));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, cue[8..12], .little));
    // the second point: name 1, position 0, "data", 0, 0, offset 100
    const p1 = cue[12 + 24 ..][0..24];
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, p1[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, p1[4..8], .little));
    try std.testing.expectEqualStrings("data", p1[8..12]);
    try std.testing.expectEqual(@as(u32, 100), std.mem.readInt(u32, p1[20..24], .little));
    // a wav with the chunk AFTER data: the audio still reads, and so do the points
    var payload: [8]u8 = undefined;
    for (0..4) |i| std.mem.writeInt(i16, payload[i * 2 ..][0..2], @intCast(i * 1000), .little);
    const blob = try testBlob(gpa, FMT_PCM, 1, 44100, 16, &payload);
    defer gpa.free(blob);
    const whole = try std.mem.concat(gpa, u8, &.{ blob, cue });
    defer gpa.free(whole);
    std.mem.writeInt(u32, whole[4..8], @intCast(whole.len - 8), .little);
    var w = try read(gpa, whole);
    defer w.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), w.frames.len);
    try std.testing.expectEqual(@as(i16, 3000), w.frames[3]);
    var pts: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 3), cuePoints(whole, &pts));
    try std.testing.expectEqualSlices(u32, &.{ 0, 100, 200 }, pts[0..3]);
    try std.testing.expectEqual(@as(usize, 0), cuePoints(blob, &pts)); // none = none
}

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
