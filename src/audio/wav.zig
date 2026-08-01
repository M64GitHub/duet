//! Minimal WAV writer — 16-bit PCM stereo, for --render golden comparisons.

const std = @import("std");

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
