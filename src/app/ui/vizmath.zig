//! Visualizer math — the movy-free half of vizview.zig (FFT, meter
//! ballistics, bar geometry) so it can run in the pure test roots.

const std = @import("std");

pub const FFT_N: usize = 1024;
const TAU: f32 = std.math.tau;

/// Fast attack, exponential release.
pub fn follow(cur: *f32, target: f32) void {
    if (target >= cur.*) {
        cur.* += (target - cur.*) * 0.55;
    } else {
        cur.* *= 0.86;
        if (cur.* < 0.004) cur.* = 0;
    }
}

/// Peak cap: rides the bar up, holds ~0.7 s, then falls accelerating.
pub fn peakCap(peak: *f32, vel: *f32, hold: *f32, cur: f32) void {
    if (cur >= peak.*) {
        peak.* = cur;
        vel.* = 0;
        hold.* = 42;
    } else if (hold.* > 0) {
        hold.* -= 1;
    } else {
        vel.* += 0.0022;
        peak.* -= vel.*;
        if (peak.* < cur) {
            peak.* = cur;
            vel.* = 0;
        }
    }
    if (peak.* < 0) peak.* = 0;
}

/// RMS -> lively 0..1 meter level.
pub fn tame(r: f32) f32 {
    return @min(std.math.pow(f32, r * 4.2, 0.65), 1.0);
}

/// Shared bar geometry (pixels; 1 text cell = 1 px wide) so the pixel
/// bars and their text labels always agree.
pub const Layout = struct { n: usize, x0: i32, bw: i32, gap: i32, mx: i32, mw: i32 };

pub fn barLayout(w_cells: usize, n_req: usize, with_master: bool) Layout {
    const w: i32 = @intCast(w_cells);
    const mw: i32 = if (with_master) 5 else 0;
    const mblock: i32 = if (with_master) mw * 2 + 2 + 4 else 0;
    const x0: i32 = 4;
    const right: i32 = 4;
    var avail: i32 = w - x0 - right - mblock;
    if (avail < 8) avail = 8;
    var n: i32 = @intCast(@max(n_req, 1));
    var bw: i32 = 9;
    var gap: i32 = 2;
    while (n * bw + (n - 1) * gap > avail) {
        if (bw > 2) {
            bw -= 1;
        } else if (gap > 1) {
            gap -= 1;
        } else if (n > 1) {
            n -= 1;
        } else break;
    }
    const need = n * bw + (n - 1) * gap;
    return .{
        .n = @intCast(n),
        .x0 = x0 + @divTrunc(@max(avail - need, 0), 2),
        .bw = bw,
        .gap = gap,
        .mx = w - right - mw * 2 - 2,
        .mw = mw,
    };
}

/// In-place iterative radix-2 FFT (bit-reversal + butterflies).
pub fn fft(re: *[FFT_N]f32, im: *[FFT_N]f32) void {
    var j: usize = 0;
    for (1..FFT_N) |i| {
        var bit: usize = FFT_N >> 1;
        while (j & bit != 0) {
            j ^= bit;
            bit >>= 1;
        }
        j |= bit;
        if (i < j) {
            std.mem.swap(f32, &re[i], &re[j]);
            std.mem.swap(f32, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= FFT_N) : (len <<= 1) {
        const ang = -TAU / @as(f32, @floatFromInt(len));
        const wpr = @cos(ang);
        const wpi = @sin(ang);
        var s: usize = 0;
        while (s < FFT_N) : (s += len) {
            var wr: f32 = 1;
            var wi: f32 = 0;
            for (0..len / 2) |k| {
                const a = s + k;
                const b = s + k + len / 2;
                const tr = re[b] * wr - im[b] * wi;
                const ti = re[b] * wi + im[b] * wr;
                re[b] = re[a] - tr;
                im[b] = im[a] - ti;
                re[a] += tr;
                im[a] += ti;
                const nwr = wr * wpr - wi * wpi;
                wi = wr * wpi + wi * wpr;
                wr = nwr;
            }
        }
    }
}

// ------------------------------------------------------------------ tests

test "fft finds a pure tone in its bin" {
    var re: [FFT_N]f32 = undefined;
    var im: [FFT_N]f32 = @splat(0);
    const bin = 37;
    for (0..FFT_N) |k| {
        re[k] = @sin(TAU * @as(f32, @floatFromInt(bin * k)) / @as(f32, FFT_N));
    }
    fft(&re, &im);
    var best: usize = 0;
    var best_m: f32 = 0;
    for (0..FFT_N / 2) |k| {
        const m = @sqrt(re[k] * re[k] + im[k] * im[k]);
        if (m > best_m) {
            best_m = m;
            best = k;
        }
    }
    try std.testing.expectEqual(@as(usize, bin), best);
    // sine amplitude 1.0 -> magnitude N/2
    try std.testing.expectApproxEqRel(@as(f32, FFT_N / 2), best_m, 0.01);
}

test "bar layout always fits the width" {
    for ([_]usize{ 1, 3, 8, 16, 32, 64 }) |n| {
        for ([_]usize{ 80, 100, 120, 200, 300 }) |w| {
            const lay = barLayout(w, n, true);
            const right = lay.x0 + @as(i32, @intCast(lay.n)) * (lay.bw + lay.gap) - lay.gap;
            try std.testing.expect(right <= lay.mx - 2);
            try std.testing.expect(lay.bw >= 2);
        }
    }
}

test "peak cap holds then falls to the bar" {
    var peak: f32 = 0;
    var vel: f32 = 0;
    var hold: f32 = 0;
    peakCap(&peak, &vel, &hold, 0.8);
    try std.testing.expectEqual(@as(f32, 0.8), peak);
    // during hold the cap stays put
    for (0..42) |_| peakCap(&peak, &vel, &hold, 0.1);
    try std.testing.expectEqual(@as(f32, 0.8), peak);
    // then it falls, eventually landing on the bar
    for (0..600) |_| peakCap(&peak, &vel, &hold, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), peak, 0.001);
}
