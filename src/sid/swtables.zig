//! SID-Wizard player tables — PAL frequency + exponential lookup.
//!
//! Bytes lifted verbatim from player.asm (WTF license, credit Hermit;
//! lines 2957-3001). The player overlays several views onto one region:
//!
//!   MEM: [11 zero bytes][FREQTBH 96][slope tail 8][FREQTBL 96][zeros]
//!         ^EXPTABH       ^FREQTBH                  ^FREQTBL
//!
//! EXPTABH doubles as an exponential curve (equal temperament: index+k
//! multiplies the value by 2^(k/12)) for calculated vibrato/slides and
//! keyboard tracking. Arp indices are masked &$7F so they can read past
//! a table's end — the adjacency above reproduces those reads exactly.
//! Reads past MEM (unreachable from well-formed data) return 0.
//!
//! Note convention: index 0 is a dummy — C-1 is index 1. A-440 at 58.
//! Verified: freq(58) = $1D44 -> 439.9 Hz @ 985248 Hz PAL clock.

pub const EXPTABH_BASE = 0; // EXPTABH = MEM[0..]
pub const FREQTBH_BASE = 11; // FREQTBH = EXPTABH + 11 (player.asm 2961)
pub const TAIL_BASE = FREQTBH_BASE + 96;
pub const FREQTBL_BASE = TAIL_BASE + 8;

pub const EXPTRESHOLD = 107; // FREQTBH_BASE + 96 = end of hi-byte range

const FREQTBH = [96]u8{
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x03, 0x03, 0x03, 0x03, 0x03,
    0x04, 0x04, 0x04, 0x04, 0x05, 0x05, 0x05, 0x06, 0x06, 0x06, 0x07, 0x07,
    0x08, 0x08, 0x09, 0x09, 0x0a, 0x0a, 0x0b, 0x0c, 0x0d, 0x0d, 0x0e, 0x0f,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x17, 0x18, 0x1a, 0x1b, 0x1d, 0x1f,
    0x20, 0x22, 0x24, 0x27, 0x29, 0x2b, 0x2e, 0x31, 0x34, 0x37, 0x3a, 0x3e,
    0x41, 0x45, 0x49, 0x4e, 0x52, 0x57, 0x5c, 0x62, 0x68, 0x6e, 0x75, 0x7c,
    0x83, 0x8b, 0x93, 0x9c, 0xa5, 0xaf, 0xb9, 0xc4, 0xd0, 0xdd, 0xea, 0xf8,
};

const FREQTBL = [96]u8{
    0x07, 0x16, 0x27, 0x38, 0x4b, 0x5e, 0x73, 0x89, 0xa1, 0xba, 0xd4, 0xf0,
    0x0d, 0x2c, 0x4e, 0x71, 0x96, 0xbd, 0xe7, 0x13, 0x42, 0x74, 0xa8, 0xe0,
    0x1b, 0x59, 0x9c, 0xe2, 0x2c, 0x7b, 0xce, 0x27, 0x84, 0xe8, 0x51, 0xc0,
    0x36, 0xb3, 0x38, 0xc4, 0x59, 0xf6, 0x9d, 0x4e, 0x09, 0xd0, 0xa2, 0x81,
    0x6d, 0x67, 0x70, 0x88, 0xb2, 0xed, 0x3a, 0x9c, 0x13, 0xa0, 0x44, 0x02,
    0xda, 0xce, 0xe0, 0x11, 0x64, 0xda, 0x75, 0x38, 0x26, 0x40, 0x89, 0x04,
    0xb4, 0x9c, 0xc0, 0x22, 0xc8, 0xb4, 0xeb, 0x71, 0x4c, 0x80, 0x12, 0x08,
    0x68, 0x38, 0x80, 0x45, 0x90, 0x68, 0xd6, 0xe3, 0x98, 0x00, 0x24, 0x10,
};

/// Slope tail after FREQTBH (kb-tracking clamp, player.asm 2979-2981).
const TAIL = [8]u8{ 0xF9, 0xFA, 0xFB, 0xFC, 0xFD, 0xFE, 0xFF, 0xFF };

/// The continuous memory image (padded so any u8 index is defined).
pub const MEM: [256]u8 = blk: {
    var m: [256]u8 = @splat(0);
    @memcpy(m[FREQTBH_BASE .. FREQTBH_BASE + 96], &FREQTBH);
    @memcpy(m[TAIL_BASE .. TAIL_BASE + 8], &TAIL);
    @memcpy(m[FREQTBL_BASE .. FREQTBL_BASE + 96], &FREQTBL);
    break :blk m;
};

/// FREQTBH[i] with the player's physical adjacency (i up to 127 valid).
pub inline fn freqHi(i: u8) u8 {
    return MEM[FREQTBH_BASE + @as(usize, i)];
}
/// FREQTBL[i] with adjacency (reads past FREQTBL yield the zero pad).
pub inline fn freqLo(i: u8) u8 {
    const idx = FREQTBL_BASE + @as(usize, i);
    return if (idx < MEM.len) MEM[idx] else 0;
}
/// EXPTABH[i] (i may be any u8 — wraps of the 8-bit index are the
/// CALLER's job, exactly like `adc` on the 6502).
pub inline fn exptabH(i: u8) u8 {
    return MEM[EXPTABH_BASE + @as(usize, i)];
}
/// EXPTABH[i-1] used by PW keyboard tracking; i==0 reads the byte
/// before the table — build-dependent on C64, defined 0 here.
pub inline fn exptabHPrev(i: u8) u8 {
    if (i == 0) return 0;
    return MEM[EXPTABH_BASE + @as(usize, i) - 1];
}

const std = @import("std");

test "A-440 lands at index 58" {
    const reg = (@as(u32, freqHi(58)) << 8) | freqLo(58);
    const hz = @as(f64, @floatFromInt(reg)) * 985248.0 / 16777216.0;
    try std.testing.expect(hz > 439.0 and hz < 441.0);
}

test "octave doubling holds across the table" {
    var i: u8 = 1;
    while (i + 12 < 96) : (i += 1) {
        const lo = (@as(u32, freqHi(i)) << 8) | freqLo(i);
        const hi = (@as(u32, freqHi(i + 12)) << 8) | freqLo(i + 12);
        // C64 table rounding: within ~1.2% of exact doubling
        const exact = lo * 2;
        const diff = if (hi > exact) hi - exact else exact - hi;
        try std.testing.expect(diff * 80 <= exact);
    }
}

test "EXPTABH view: 11 zeros then FREQTBH" {
    var i: u8 = 0;
    while (i < 11) : (i += 1) try std.testing.expectEqual(@as(u8, 0), exptabH(i));
    try std.testing.expectEqual(freqHi(0), exptabH(11));
    try std.testing.expectEqual(freqHi(95), exptabH(11 + 95));
    try std.testing.expectEqual(@as(u8, 0xF9), exptabH(EXPTRESHOLD));
}
