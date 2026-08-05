//! SID-Wizard player tables — PAL frequency + exponential lookup.
//!
//! Bytes lifted verbatim from player.asm (WTF license, credit Hermit;
//! lines 2957-3001). The player overlays several views onto one region:
//!
//!   MEM: [11 zero bytes][FREQTBH 96][slope tail 8][FREQTBL 96][SEQ_FX 45]
//!         ^EXPTABH       ^FREQTBH                  ^FREQTBL
//!
//! EXPTABH doubles as an exponential curve (equal temperament: index+k
//! multiplies the value by 2^(k/12)) for calculated vibrato/slides and
//! keyboard tracking. Arp indices are masked &$7F so they can read past
//! a table's end — the adjacency above reproduces those reads exactly,
//! INCLUDING the last stretch, where FREQTBL runs out and the player's
//! own code begins (see SEQFX; that one varies with the chip count, so
//! MEM is four images).
//!
//! The image covers EVERY u8 index, because the PW keyboard track can
//! reach every one of them: SETPWID's `adc DPITCH,x / tay / lda EXPTABH,y
//! / sbc EXPTABH-1,y` (2381-2387) indexes from EXPTABH with a full byte,
//! and a pulse row's third column is whatever byte the table walk landed
//! on. ramos.swt reads index $FF on a voice holding PKBDTRK $FF with
//! DPITCH 0 — 45 bytes past FREQTBL, not 32 — and the 146-point residue
//! HISTORY s20's reading of ramos read as "a PW sweep two calls out of phase" was
//! entirely this: the sweep is in perfect phase (probe-verified against
//! the export's own PWEEPCNT), the byte under it was zero instead of code.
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

/// What sits AFTER FREQTBL: the player's own SEQ_FX routine (player.asm
/// 3005 — FREQTBL is the last thing before ";**** EFFECTS' SECTION"), so
/// an arp index of 96..127 reads OPCODES as pitch bytes. It is not
/// garbage in practice: real tunes do it on purpose (egblues' e-piano
/// attack is `arp $30` on a note at index 52 -> 100), and the bytes are
/// the same in every NORMAL-driver export because they are the same
/// instructions:
///
///   SEQ_FX  cmp #$A0 / bcs chVolFx / sbc #$8F / sta TRANSP2,x / rts
///   chVolFx cmp #$B0 / bcs chTmpFx / and #$0F / [per-chip dispatch]
///
/// Only the operands move, and they move ONLY with SID_AMOUNT: TRANSP2
/// and SEQVOLU sit at fixed addresses for a given CHN_AMOUNT, and the
/// `bcs chTmpFx` displacement grows 8 bytes per extra chip ($06/$0E/
/// $16/$1E) because each one adds a `cpx / bcc / sta` volume case. So
/// one row per chip count is the whole truth, verified byte-for-byte
/// against all 21 NORMAL exports in the SW tree (13x 1SID, 3x 2SID,
/// 4x 3SID, 1x 4SID).
///
/// 45 bytes, not 32: that is the rest of the image (FREQTBL_BASE + 96 +
/// 45 = 256), so every u8 index into MEM is a byte the C64 would really
/// have read. FREQTBL's own overrun stops at 127 (arp indices are masked
/// &$7F) but the PW keyboard track indexes EXPTABH with a whole byte —
/// see the module header. The tail is more of the same routine, and the
/// same verification holds: constant per chip count across all 21.
///
/// The light/extra/bare/demo drivers assemble differently and would need
/// their own rows — the same "we implement NORMAL" line the scoreboard
/// already draws. SID-Wizard's EDITOR is different again (its variables
/// live elsewhere), so a tune that reads here does not sound identical
/// in the editor and in its own export. Undefined on the C64; we match
/// the export, because that is what the oracle is.
const SEQFX: [4][45]u8 = .{
    .{ 0xc9, 0xa0, 0xb0, 0x06, 0xe9, 0x8f, 0x9d, 0x8f, 0x10, 0x60, 0xc9, 0xb0, 0xb0, 0x06, 0x29, 0x0f, 0x8d, 0xb4, 0x11, 0x60, 0xc9, 0xf0, 0xb0, 0x05, 0xe9, 0xaf, 0x9d, 0x8e, 0x10, 0x60, 0x00, 0x0a, 0x0e, 0x13, 0x17, 0x1f, 0x2b, 0x00, 0xc9, 0x78, 0x10, 0x09, 0x8d, 0xab, 0x18 },
    .{ 0xc9, 0xa0, 0xb0, 0x06, 0xe9, 0x8f, 0x9d, 0xa5, 0x10, 0x60, 0xc9, 0xb0, 0xb0, 0x0e, 0x29, 0x0f, 0xe0, 0x15, 0x90, 0x04, 0x8d, 0x30, 0x13, 0x60, 0x8d, 0x2b, 0x13, 0x60, 0xc9, 0xf0, 0xb0, 0x05, 0xe9, 0xaf, 0x9d, 0xa4, 0x10, 0x60, 0x00, 0x0a, 0x0e, 0x13, 0x17, 0x1f, 0x2b },
    .{ 0xc9, 0xa0, 0xb0, 0x06, 0xe9, 0x8f, 0x9d, 0xa6, 0x10, 0x60, 0xc9, 0xb0, 0xb0, 0x16, 0x29, 0x0f, 0xe0, 0x2a, 0x90, 0x04, 0x8d, 0x5a, 0x14, 0x60, 0xe0, 0x15, 0x90, 0x04, 0x8d, 0x55, 0x14, 0x60, 0x8d, 0x50, 0x14, 0x60, 0xc9, 0xf0, 0xb0, 0x05, 0xe9, 0xaf, 0x9d, 0xa5, 0x10 },
    .{ 0xc9, 0xa0, 0xb0, 0x06, 0xe9, 0x8f, 0x9d, 0xd1, 0x10, 0x60, 0xc9, 0xb0, 0xb0, 0x1e, 0x29, 0x0f, 0xe0, 0x3f, 0x90, 0x04, 0x8d, 0x83, 0x15, 0x60, 0xe0, 0x2a, 0x90, 0x04, 0x8d, 0x7e, 0x15, 0x60, 0xe0, 0x15, 0x90, 0x04, 0x8d, 0x79, 0x15, 0x60, 0x8d, 0x74, 0x15, 0x60, 0xc9 },
};

/// The continuous memory image, one per chip count — every one of the
/// 256 bytes is the player's, none is padding. Only the stretch past
/// FREQTBL differs between the images.
pub const MEM: [4][256]u8 = blk: {
    var all: [4][256]u8 = @splat(@splat(0));
    for (&all, 0..) |*m, chips| {
        @memcpy(m[FREQTBH_BASE .. FREQTBH_BASE + 96], &FREQTBH);
        @memcpy(m[TAIL_BASE .. TAIL_BASE + 8], &TAIL);
        @memcpy(m[FREQTBL_BASE .. FREQTBL_BASE + 96], &FREQTBL);
        @memcpy(m[FREQTBL_BASE + 96 ..], &SEQFX[chips]);
    }
    break :blk all;
};

/// The byte at EXPTABH-1, which PW keyboard tracking reads when the
/// index wraps to 0 (`sbc EXPTABH-1,y` with Y=0). It is the `rts` that
/// ends the routine before the table — $60 in all 21 NORMAL exports,
/// every chip count.
pub const EXP_PREV = 0x60;

/// Chip count -> MEM row. Anything outside 1..4 reads the 1SID image.
pub inline fn memOf(sids: u8) *const [256]u8 {
    return &MEM[if (sids >= 1 and sids <= 4) sids - 1 else 0];
}

/// FREQTBH[i] with the player's physical adjacency (i up to 127 valid —
/// the reads past its 96 entries land in TAIL then in FREQTBL itself,
/// which is why this one needs no chip count).
pub inline fn freqHi(i: u8) u8 {
    return MEM[0][FREQTBH_BASE + @as(usize, i)];
}
/// FREQTBL[i] with adjacency. Past its 96 entries this is SEQ_FX's
/// opcode stream, so the chip count picks the image (see SEQFX).
pub inline fn freqLo(i: u8, sids: u8) u8 {
    return memOf(sids)[FREQTBL_BASE + @as(usize, i)];
}
/// EXPTABH[i] (i may be any u8 — wraps of the 8-bit index are the
/// CALLER's job, exactly like `adc` on the 6502). Takes the chip count
/// for the same reason freqLo does: a high enough index reads the
/// player's own code, and that code moves with CHN_AMOUNT.
pub inline fn exptabH(i: u8, sids: u8) u8 {
    return memOf(sids)[EXPTABH_BASE + @as(usize, i)];
}
/// EXPTABH[i-1] used by PW keyboard tracking; i==0 reads the byte
/// BEFORE the table (see EXP_PREV — an `rts`, not padding).
pub inline fn exptabHPrev(i: u8, sids: u8) u8 {
    if (i == 0) return EXP_PREV;
    return memOf(sids)[EXPTABH_BASE + @as(usize, i) - 1];
}

const std = @import("std");

test "A-440 lands at index 58" {
    const reg = (@as(u32, freqHi(58)) << 8) | freqLo(58, 1);
    const hz = @as(f64, @floatFromInt(reg)) * 985248.0 / 16777216.0;
    try std.testing.expect(hz > 439.0 and hz < 441.0);
}

test "octave doubling holds across the table" {
    var i: u8 = 1;
    while (i + 12 < 96) : (i += 1) {
        const lo = (@as(u32, freqHi(i)) << 8) | freqLo(i, 1);
        const hi = (@as(u32, freqHi(i + 12)) << 8) | freqLo(i + 12, 1);
        // C64 table rounding: within ~1.2% of exact doubling
        const exact = lo * 2;
        const diff = if (hi > exact) hi - exact else exact - hi;
        try std.testing.expect(diff * 80 <= exact);
    }
}

test "EXPTABH view: 11 zeros then FREQTBH" {
    var i: u8 = 0;
    while (i < 11) : (i += 1) try std.testing.expectEqual(@as(u8, 0), exptabH(i, 1));
    try std.testing.expectEqual(freqHi(0), exptabH(11, 1));
    try std.testing.expectEqual(freqHi(95), exptabH(11 + 95, 1));
    try std.testing.expectEqual(@as(u8, 0xF9), exptabH(EXPTRESHOLD, 1));
}

test "the image runs to $FF, and the top of it is the chip count's" {
    // ramos.swt's PW keyboard track reads index $FF/$FE on a 3SID player:
    // `lda EXPTABH,y / sbc EXPTABH-1,y` = $10 - $A5, which is what its own
    // export holds there (probe-verified, PWHI $01 -> $6B).
    try std.testing.expectEqual(@as(u8, 0x10), exptabH(0xFF, 3));
    try std.testing.expectEqual(@as(u8, 0xA5), exptabHPrev(0xFF, 3));
    // and it is NOT the 1SID image's byte — the tail moves with CHN_AMOUNT
    try std.testing.expectEqual(@as(u8, 0x18), exptabH(0xFF, 1));
    try std.testing.expectEqual(@as(u8, 0x60), exptabHPrev(0, 1)); // the rts
}
