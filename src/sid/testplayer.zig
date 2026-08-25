//! M5 register-level smoke player — proves the multispeed frame lanes with
//! real 6581 sounds. No file format, just register writes on schedule:
//!
//!   lane 0 @  50 Hz (1x): bass line — gated pulse, note walk
//!   lane 1 @ 100 Hz (2x): pulse-width sweep on the bass + noise hats
//!   lane 2 @ 200 Hz (4x): classic fast arpeggio chord shimmer
//!
//! This is exactly the write-pattern a multispeed .sid uses; the SID
//! instrument format (M6) drives the same lanes from pattern data.

const std = @import("std");
const eng = @import("engine.zig");

/// The 16-bit frequency register for `hz`, CLAMPED at the chip's
/// ceiling (0xFFFF ~ 3.85 kHz on PAL): the noise hats ask for 9 kHz,
/// which no SID can play. The unclamped cast wrapped in ReleaseFast
/// (9000 Hz became ~1.3 kHz — the hat this test played for years) and
/// panics in Debug (s129, the first Debug run of the self-tests).
fn freqReg(hz: f64) u16 {
    return @intFromFloat(@min(hz * 16777216.0 / eng.PAL_CLOCK, 65535.0));
}

fn noteHz(midi: f64) f64 {
    return 440.0 * std.math.pow(f64, 2.0, (midi - 69.0) / 12.0);
}

// voice register offsets
const FREQ_LO = 0;
const FREQ_HI = 1;
const PW_LO = 2;
const PW_HI = 3;
const CTRL = 4;
const AD = 5;
const SR = 6;

pub const TestPlayer = struct {
    f50: u32 = 0,
    f100: u32 = 0,
    f200: u32 = 0,
    inited: bool = false,

    const BASS: [4]f64 = .{ 36, 36, 43, 31 }; // C2 C2 G2 G1 (midi)
    const CHORD: [3]f64 = .{ 60, 64, 67 }; // C4 E4 G4

    pub fn frameFn(ctx: *anyopaque, e: *eng.SidEngine, lane: usize) void {
        const self: *TestPlayer = @ptrCast(@alignCast(ctx));
        if (!self.inited) self.initSid(e);
        switch (lane) {
            0 => self.tick50(e),
            1 => self.tick100(e),
            2 => self.tick200(e),
            else => {},
        }
    }

    fn vwrite(e: *eng.SidEngine, voice: u8, reg: u8, val: u8) void {
        e.write(0, voice * 7 + reg, val);
    }

    fn setFreq(e: *eng.SidEngine, voice: u8, hz: f64) void {
        const fr = freqReg(hz);
        vwrite(e, voice, FREQ_LO, @truncate(fr));
        vwrite(e, voice, FREQ_HI, @truncate(fr >> 8));
    }

    fn initSid(self: *TestPlayer, e: *eng.SidEngine) void {
        self.inited = true;
        e.write(0, 24, 0x0F); // volume max, no filter routing
        // voice 0: bass (pulse)
        vwrite(e, 0, AD, 0x09);
        vwrite(e, 0, SR, 0x8A);
        vwrite(e, 0, PW_HI, 0x08); // 50% pulse
        // voice 1: arp (sawtooth, held gate)
        vwrite(e, 1, AD, 0x00);
        vwrite(e, 1, SR, 0xB0);
        // voice 2: noise hats
        vwrite(e, 2, AD, 0x03);
        vwrite(e, 2, SR, 0x00);
    }

    fn tick50(self: *TestPlayer, e: *eng.SidEngine) void {
        const step = (self.f50 / 16) % BASS.len;
        switch (self.f50 % 16) {
            0 => {
                setFreq(e, 0, noteHz(BASS[step]));
                vwrite(e, 0, CTRL, 0x41); // pulse + gate on
            },
            12 => vwrite(e, 0, CTRL, 0x40), // gate off (release)
            else => {},
        }
        self.f50 += 1;
    }

    fn tick100(self: *TestPlayer, e: *eng.SidEngine) void {
        // 2x lane: pulse-width sweep on the bass — triangle 0x400..0xC00
        const phase: u32 = self.f100 % 256;
        const tri: u32 = if (phase < 128) phase else 256 - phase;
        const pw: u16 = @intCast(0x400 + tri * 16);
        vwrite(e, 0, PW_LO, @truncate(pw));
        vwrite(e, 0, PW_HI, @truncate(pw >> 8));
        // noise hats every 0.25s, closed/open alternating
        const h = self.f100 % 25;
        if (h == 0) {
            setFreq(e, 2, 9000.0);
            vwrite(e, 2, CTRL, 0x81); // noise + gate
        } else if (h == 3) {
            vwrite(e, 2, CTRL, 0x80);
        }
        self.f100 += 1;
    }

    fn tick200(self: *TestPlayer, e: *eng.SidEngine) void {
        // 4x lane: the classic chord arpeggio shimmer
        const semis = CHORD[self.f200 % CHORD.len];
        setFreq(e, 1, noteHz(semis + 12));
        if (self.f200 == 0) vwrite(e, 1, CTRL, 0x21); // saw + gate, held
        self.f200 += 1;
    }
};
