//! Pitch & waveform tables — IT's tables, generated at comptime from their
//! formula, 65536 * 2^(i/n). ITTECH.TXT prints all four (its
//! `FineLinearSlideUpTable` … `LinearSlideDownTable`), every one ROUNDED.
//!
//! THE FINE PAIR ROUNDS (s165, XXVII.f — F52): ITTECH, openmpt and Schism
//! agree, and this file truncated them until s165 — one unit in 65536 is
//! 0.026 cents PER MULTIPLY: nothing on one note, 1.4 c after sixty ticks
//! of a G02 glide, and a whole tick late at every semitone an S11
//! glissando crosses. The fine-down table is IT's literal values
//! (entries 11 and 15 are not the formula's, on both players).
//!
//! THE COARSE PAIR ROUNDS TOO (s165c, F55 — m64's ruling, "ok to round"):
//! ITTECH.TXT prints it rounded and openmpt computes it so; Schism floors
//! it, and this file truncated it from the first session until s165c. It is
//! also the NOTE LADDER (`frequencyFromNote`), so the change moves every
//! note of every song by at most one unit in 65536 — 0.026 cents, under
//! 1 Hz — toward IT's own table and the oracle, and away from the witness by
//! the same hair (1_channel_moog's glides: pitch p90 27.1 -> 10.2 c against
//! openmpt, 13.4 -> 25.0 c against Schism). IT's text is the measure, the
//! oracle the bar, the witness a witness (SETTLED).

const std = @import("std");

fn genLinear(comptime n: usize, comptime denom: f64, comptime up: bool, comptime round: bool) [n]u32 {
    @setEvalBranchQuota(200_000);
    var t: [n]u32 = undefined;
    for (&t, 0..) |*v, i| {
        const e = @as(f64, @floatFromInt(i)) / denom;
        const f = if (up) std.math.exp2(e) else std.math.exp2(-e);
        v.* = @intFromFloat(if (round) @round(f * 65536.0) else f * 65536.0);
    }
    return t;
}

/// 65536 * 2^(i/192) — i in 1/16ths of a semitone (192 per octave)
pub const linear_slide_up = genLinear(256, 192.0, true, true);
pub const linear_slide_down = genLinear(256, 192.0, false, true);
/// 65536 * 2^(i/768) — fine slides, 1/64ths of a semitone
pub const fine_linear_slide_up = genLinear(16, 768.0, true, true);
/// IT's own: the formula but for entry 11 (64888, not 64889) and entry 15
/// (64645, not 64655) — ITTECH.TXT's DW line, openmpt's and Schism's
/// table alike (entry 0 is never read: a slide of 0 does not slide).
pub const fine_linear_slide_down = [16]u32{
    65536, 65477, 65418, 65359, 65300, 65241, 65182, 65123,
    65065, 65006, 64947, 64888, 64830, 64772, 64713, 64645,
};

pub const sine_table: [256]i8 = blk: {
    @setEvalBranchQuota(200_000);
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| {
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 256.0;
        v.* = @intFromFloat(@round(64.0 * @sin(a)));
    }
    break :blk t;
};

/// IT'S WAVEFORM PAIR, AND IT IS ONE PAIR (s147, XXV.k). Vibrato
/// (`S3x`), tremolo (`S4x`) and panbrello (`S5x`) all read THESE —
/// measured off openmpt 0.8.9 entry by entry with the DC probe, at a
/// depth whose scale is exactly 1 so a render IS the table
/// (`internal_docs/BATTERY.md` § THE DC PROBE, § THE WAVEFORM TABLES).
/// XXV.f read them for panbrello alone and kept a second, divergent
/// copy here for the other two because changing those moved the sound
/// baseline; XXV.k moved it, and the copies are gone.
///
/// RAMP DOWN is `64 - ((i+1)>>1)`: 64, 63, 63, 62, 62 ... -64. The
/// `+1` is INVISIBLE to vibrato and tremolo and load-bearing for
/// panbrello — those two step the position by `speed*4`, so it is
/// always a multiple of 4 and the two spellings agree on every EVEN
/// index; panbrello steps by `speed` and lands on odd ones. The test
/// below proves it, which is why this half of XXV.k moved no render.
pub const ramp_down_table: [256]i8 = blk: {
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| v.* = @intCast(64 - (@as(i32, @intCast(i)) + 1) / 2);
    break :blk t;
};

/// SQUARE is UNIPOLAR — 64 for the first half, 0 for the second, never
/// -64. This is the whole audible content of XXV.k's table fix: the
/// bipolar square this tree carried from M4 to s147 swung an `S32`
/// vibrato and an `S42` tremolo twice as far as IT does and in the
/// wrong direction for half of every cycle. `player.zig`'s sample
/// AUTO-VIBRATO block has always had this shape inline (it was written
/// from ITTECH directly); the channel commands now agree with it.
pub const square_table: [256]i8 = blk: {
    var t: [256]i8 = undefined;
    for (&t, 0..) |*v, i| v.* = if (i < 128) 64 else 0;
    break :blk t;
};


/// volume-column g (tone portamento) parameter -> Gxx rate
pub const vc_portamento = [10]u8{ 0, 1, 4, 8, 16, 32, 64, 96, 128, 255 };

test "table anchors" {
    try std.testing.expectEqual(@as(u32, 65536), linear_slide_up[0]);
    try std.testing.expectEqual(@as(u32, 131072), linear_slide_up[192]); // +1 octave
    try std.testing.expectEqual(@as(u32, 32768), linear_slide_down[192]); // -1 octave
    try std.testing.expectEqual(@as(u32, 65536), fine_linear_slide_up[0]);
    // THE FINE PAIR ROUNDS (s165, XXVII.f — F52): ITTECH.TXT, openmpt
    // and Schism; the fine-down table keeps IT's own 11 and 15. THE COARSE
    // PAIR ROUNDS TOO (s165c, F55, m64's ruling): 65536 * 2^(2/192) is
    // 66010.87, ITTECH's DW line says 66011, and so does this table now
    // (66010 truncated, until s165c).
    try std.testing.expectEqual(@as(u32, 66011), fine_linear_slide_up[8]);
    try std.testing.expectEqual(@as(u32, 66011), linear_slide_up[2]);
    try std.testing.expectEqual(@as(u32, 65065), linear_slide_down[2]);
    try std.testing.expectEqual(@as(u32, 64888), fine_linear_slide_down[11]);
    try std.testing.expectEqual(@as(u32, 64645), fine_linear_slide_down[15]);
    try std.testing.expectEqual(@as(i8, 0), sine_table[0]);
    try std.testing.expectEqual(@as(i8, 64), sine_table[64]);
    try std.testing.expectEqual(@as(i8, -64), sine_table[192]);
    // IT's pair, measured off openmpt (s147, XXV.f for panbrello,
    // XXV.k for vibrato and tremolo — one pair now, not two)
    try std.testing.expectEqual(@as(i8, 64), ramp_down_table[0]);
    try std.testing.expectEqual(@as(i8, 63), ramp_down_table[1]);
    try std.testing.expectEqual(@as(i8, 63), ramp_down_table[2]);
    try std.testing.expectEqual(@as(i8, 0), ramp_down_table[128]);
    try std.testing.expectEqual(@as(i8, -64), ramp_down_table[255]);
    try std.testing.expectEqual(@as(i8, 64), square_table[127]);
    // UNIPOLAR: the second half is 0, never -64 (XXV.k)
    try std.testing.expectEqual(@as(i8, 0), square_table[128]);
    try std.testing.expectEqual(@as(i8, 0), square_table[255]);
}

test "s147: the ramp's +1 is invisible to vibrato and tremolo" {
    // WHY XXV.k's RAMP HALF MOVED NO RENDER, proved rather than
    // asserted. `waveValue` walks the table at `speed*4` per tick from
    // a position that starts at 0, so a vibrato or tremolo can only
    // ever land on a MULTIPLE OF 4 -- and `64 - (i>>1)` (this tree's
    // table from M4 to s147) and `64 - ((i+1)>>1)` (IT's, above) agree
    // on every even index, because `(i+1)>>1 == i>>1` when i is even.
    // Panbrello steps by `speed`, lands on odd indices, and is the only
    // command that can tell the two apart -- which is what XXV.f
    // measured and why the second copy existed at all.
    var i: usize = 0;
    while (i < 256) : (i += 4) {
        const old_form: i8 = @intCast(64 - @divTrunc(@as(i32, @intCast(i)), 2));
        try std.testing.expectEqual(old_form, ramp_down_table[i]);
    }
    // ... and on an ODD index they differ by exactly one step
    try std.testing.expectEqual(@as(i8, 63), ramp_down_table[1]); // old: 64
    try std.testing.expectEqual(@as(i8, 62), ramp_down_table[3]); // old: 63
}
