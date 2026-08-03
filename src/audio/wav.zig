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

pub fn writeStereo16(path: []const u8, rate: u32, interleaved: []const f32) !void {
    const file = try std.fs.cwd().createFile(path, .{});
    defer file.close();

    const n_samples = interleaved.len; // total i16 samples (frames * 2)
    const data_bytes: u32 = @intCast(n_samples * 2);

    var header: [44]u8 = undefined;
    @memcpy(header[0..4], "RIFF");
    std.mem.writeInt(u32, header[4..8], 36 + data_bytes, .little);
    @memcpy(header[8..12], "WAVE");
    @memcpy(header[12..16], "fmt ");
    std.mem.writeInt(u32, header[16..20], 16, .little);
    std.mem.writeInt(u16, header[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, header[22..24], 2, .little); // stereo
    std.mem.writeInt(u32, header[24..28], rate, .little);
    std.mem.writeInt(u32, header[28..32], rate * 4, .little); // byte rate
    std.mem.writeInt(u16, header[32..34], 4, .little); // block align
    std.mem.writeInt(u16, header[34..36], 16, .little); // bits
    @memcpy(header[36..40], "data");
    std.mem.writeInt(u32, header[40..44], data_bytes, .little);
    try file.writeAll(&header);

    // convert + write in chunks
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < n_samples) {
        // @as(usize, ...) matters: @min with a comptime bound range-narrows
        // the result type, and `n * 2` then overflows at full chunks
        const n: usize = @min(@as(usize, buf.len / 2), n_samples - i);
        for (0..n) |j| {
            const s = std.math.clamp(interleaved[i + j], -1.0, 1.0);
            const v: i16 = @intFromFloat(s * 32767.0);
            std.mem.writeInt(i16, buf[j * 2 ..][0..2], v, .little);
        }
        try file.writeAll(buf[0 .. n * 2]);
        i += n;
    }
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
