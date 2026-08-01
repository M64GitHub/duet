//! Pitch & waveform tables — IT's tables (schism player/tables.c), generated
//! at comptime from the same formulas. Entries can differ from the shipped
//! C tables by ±1 (trunc vs round in the original generator) — that is
//! ~0.003 cents, far below audibility; spot checks below pin the anchors.

const std = @import("std");

fn genLinear(comptime n: usize, comptime denom: f64, comptime up: bool) [n]u32 {
    @setEvalBranchQuota(200_000);
    var t: [n]u32 = undefined;
    for (&t, 0..) |*v, i| {
        const e = @as(f64, @floatFromInt(i)) / denom;
        const f = if (up) std.math.exp2(e) else std.math.exp2(-e);
        v.* = @intFromFloat(f * 65536.0);
    }
    return t;
}

/// 65536 * 2^(i/192) — i in 1/16ths of a semitone (192 per octave)
pub const linear_slide_up = genLinear(256, 192.0, true);
pub const linear_slide_down = genLinear(256, 192.0, false);
/// 65536 * 2^(i/768) — fine slides, 1/64ths of a semitone
pub const fine_linear_slide_up = genLinear(16, 768.0, true);
pub const fine_linear_slide_down = genLinear(16, 768.0, false);

pub const sine_table: [256]i8 = blk: {
    @setEvalBranchQuota(200_000);
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| {
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 256.0;
        v.* = @intFromFloat(@round(64.0 * @sin(a)));
    }
    break :blk t;
};

pub const ramp_down_table: [256]i8 = blk: {
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| {
        // 64 at 0 falling to -64 (sawtooth down)
        v.* = @intCast(64 - @as(i32, @intCast(i)) / 2);
    }
    break :blk t;
};

pub const square_table: [256]i8 = blk: {
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| v.* = if (i < 128) 64 else -64;
    break :blk t;
};

/// volume-column g (tone portamento) parameter -> Gxx rate
pub const vc_portamento = [10]u8{ 0, 1, 4, 8, 16, 32, 64, 96, 128, 255 };

test "table anchors" {
    try std.testing.expectEqual(@as(u32, 65536), linear_slide_up[0]);
    try std.testing.expectEqual(@as(u32, 131072), linear_slide_up[192]); // +1 octave
    try std.testing.expectEqual(@as(u32, 32768), linear_slide_down[192]); // -1 octave
    try std.testing.expectEqual(@as(u32, 65536), fine_linear_slide_up[0]);
    try std.testing.expectEqual(@as(i8, 0), sine_table[0]);
    try std.testing.expectEqual(@as(i8, 64), sine_table[64]);
    try std.testing.expectEqual(@as(i8, -64), sine_table[192]);
}
