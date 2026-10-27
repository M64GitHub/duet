//! THE SEND FX (M32, the I.3f dream) — four send units, the buses that
//! feed them, and the returns that come back into the mix.
//!
//! THE SHAPE, in one paragraph: every MIXING strip (an IT channel, a
//! chip, a DUST or DUSK slot, the IT-SUM) carries four SEND amounts,
//! 0..100. A strip's send
//! taps the signal where the strip already exists — post its own fader,
//! post its own pan — and adds it, scaled, into one of four BUSES. Each
//! bus runs through its unit (DELAY · REVERB · CHORUS · DRIVE) and the
//! wet result returns into the master bus, BEFORE the master chain, so
//! the room's EQ/fader/comp/limiter hear the wet exactly as you do.
//!
//! THE TAPS ARE SLICES, NOT OFFSETS. A renderer never has to know where
//! its span sits inside the callback's buffer: it is handed a `Taps`
//! whose four slices run PARALLEL to the buffer it was given, and it
//! writes at its own frame offsets. That is the whole reason the PCM
//! side (player.zig, which slices at tick boundaries) and the SID side
//! (engine.zig, which slices at lane boundaries) can both feed the same
//! bus without either one learning the other's arithmetic.
//!
//! THE TRANSPARENCY RULE holds exactly as it does for the rest of the
//! room (dsp.zig): every unit is BORN BYPASSED and every send is born
//! 0, a bypassed unit is the indirection not taken, and a strip with no
//! live send is never routed through a tap at all — so a virgin room
//! still renders byte-identical to a build that never heard of the FX.
//!
//! PARAMETER TRAVEL is `chan_setup_gen`'s pattern, verbatim: the UI owns
//! the knobs inside `dsp.Room`, writes fields, bumps `room_gen` with
//! `.release`; the rack copies what it needs at `begin()` under
//! `.acquire`. No locks, no allocations, no I/O — but the BUFFERS are
//! big (about a megabyte), so the rack is heap-allocated by its owner
//! and never lives on a stack.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const dsp = @import("dsp.zig");
const inplace = @import("../inplace.zig"); // XXIX.B2: the rack is built through a pointer
/// M33 only: the four `.it` effect bytes the grid's sends ride, kept
/// where the format spells them (a pure module — no cycle here).
const itf = @import("../it/format.zig");

/// DELAY · REVERB · CHORUS · DRIVE. The order is the page order, the
/// send-row order (A/B/C/D) and the `.zon` order — one list, so a unit
/// cannot be called B in one place and C in another.
pub const N_UNITS = 4;
pub const Unit = enum(u8) { delay, reverb, chorus, drive };

/// A send amount is a QUANTITY, so it reads decimal (the s48 rule):
/// 0..100, and the gain is linear — 50 really is half of the strip.
pub const SEND_MAX: u8 = 100;

/// The longest span a bus can hold, and the slice `Engine.render` cuts a
/// longer host block into: TWICE THE SPAN (`dsp.SPAN_FRAMES`, a
/// compile-time size since XXIX.B5, `src/options.zig`), 8,192 frames by
/// default. The live callback asks for a few hundred frames and
/// `bounce.CHUNK` is 4,096, so the rack has never been asked for more than
/// half of it; the factor is kept because the Engine's slice is a host
/// chunk, and THE CHUNK LAW is not exact on every song (GOTCHAS § Our own
/// architecture): at FX_SPAN = the span, a host asking 8,192 frames a call
/// was measured hearing other bytes than before. An oversized call is
/// not a crash: `begin` refuses the whole callback (see there).
pub const FX_SPAN: usize = 2 * dsp.SPAN_FRAMES;

/// The rack is built for DUET's own rate. Everything time-based clamps
/// against the buffer it actually has, so a device that hands us
/// another rate loses time range, never memory safety.
pub const FX_RATE: u32 = 48000;

// ============================================================== the knobs
//
// All four unit structs are the `.zon`/editor shape — plain values, no
// state — and each knows when it is VIRGIN, which is what keeps an
// untouched rack out of the saved file entirely.

/// How the echo sits in the room. PING is the born default: m64's
/// stereo panning echo, repeats bouncing L -> R -> L.
pub const DelayMode = enum(u8) { mono, wide, ping };

/// The TIME ladder, in HALF ROWS — so the ring holds the dotted and
/// half-row stops a tracker actually wants (0.5R, 1R, 1.5R, 2R, 3R...)
/// without a fraction anywhere in the data.
pub const ROWS2_LADDER = [_]u8{ 1, 2, 3, 4, 6, 8, 12, 16, 24, 32 };
pub const MS_MIN: u16 = 10;
pub const MS_MAX: u16 = 2000;

pub const Delay = struct {
    on: bool = false,
    /// true = the time is ROWS and follows the song's live speed/tempo;
    /// false = free-running milliseconds.
    sync: bool = true,
    rows2: u8 = 6, // 3 rows
    ms: u16 = 375,
    fdbk: u8 = 40, // 0..95 %
    tone: i8 = 0, // -50 darker .. +50 thinner, in the FEEDBACK path
    mode: DelayMode = .ping,
    width: u8 = 100, // how far apart the two taps sit
    to_rev: u8 = 0, // % of the echo poured into the REVERB
    duck: u8 = 0, // 0 = off, exactly
    /// THE RETURN (XI.2): its level and its own 3-band EQ. The return
    /// is a console STRIP, so both live here beside the unit they come
    /// back from — one fact, one home, and `virgin` keeps covering it.
    ret_db: f32 = 0,
    ret_eq: dsp.Eq = .{},

    pub fn virgin(self: *const Delay) bool {
        return std.meta.eql(self.*, Delay{});
    }
};

/// The tank's size, as three named rooms rather than a continuous knob:
/// scaling the delay lines under a live tail is a click, and a switch
/// you press deliberately is honest about that.
pub const Space = enum(u8) { room, plate, hall };

pub const Reverb = struct {
    on: bool = false,
    space: Space = .plate,
    decay: u8 = 60, // 0..100 -> RT60 0.25 .. 12 s
    damp: u8 = 40, // 0..100, how fast the highs leave the tail
    pre_ms: u8 = 20, // 0..200 ms before the tail starts
    width: u8 = 100,
    locut: u8 = 20, // 0..100 -> 20 .. 400 Hz off the tail's bottom
    duck: u8 = 0,
    ret_db: f32 = 0,
    ret_eq: dsp.Eq = .{},

    pub fn virgin(self: *const Reverb) bool {
        return std.meta.eql(self.*, Reverb{});
    }
};

pub const Chorus = struct {
    on: bool = false,
    rate: u8 = 30, // 0..100 -> 0.05 .. 8 Hz
    depth: u8 = 40, // 0..100 -> 0 .. 10 ms of sweep
    voices: u8 = 3, // 2..4
    spread: u8 = 100, // how far the voices sit apart
    fdbk: i8 = 0, // -95..+95 — past ~40 it is a flanger
    tone: i8 = 0,
    duck: u8 = 0,
    ret_db: f32 = 0,
    ret_eq: dsp.Eq = .{},

    pub fn virgin(self: *const Chorus) bool {
        return std.meta.eql(self.*, Chorus{});
    }
};

/// SOFT saturates, HARD clips, FOLD reflects back on itself, CRUSH is
/// the C64 one: quantize the bits and hold the rate.
pub const Shape = enum(u8) { soft, hard, fold, crush };

pub const Drive = struct {
    on: bool = false,
    shape: Shape = .soft,
    drive: u8 = 30, // 0..100 -> 0 .. +36 dB into the shaper
    tone: i8 = 0,
    bits: u8 = 8, // CRUSH: 1..16
    rate_div: u8 = 1, // CRUSH: hold every N samples, 1..64
    duck: u8 = 0,
    ret_db: f32 = 0,
    ret_eq: dsp.Eq = .{},

    pub fn virgin(self: *const Drive) bool {
        return std.meta.eql(self.*, Drive{});
    }
};

/// Every unit's knobs, as the room carries them.
pub const Knobs = struct {
    delay: Delay = .{},
    reverb: Reverb = .{},
    chorus: Chorus = .{},
    drive: Drive = .{},

    pub fn virgin(self: *const Knobs) bool {
        return self.delay.virgin() and self.reverb.virgin() and
            self.chorus.virgin() and self.drive.virgin();
    }

    pub fn isOn(self: *const Knobs, u: Unit) bool {
        return switch (u) {
            .delay => self.delay.on,
            .reverb => self.reverb.on,
            .chorus => self.chorus.on,
            .drive => self.drive.on,
        };
    }

    pub fn retDb(self: *const Knobs, u: Unit) f32 {
        return switch (u) {
            .delay => self.delay.ret_db,
            .reverb => self.reverb.ret_db,
            .chorus => self.chorus.ret_db,
            .drive => self.drive.ret_db,
        };
    }

    /// A return's own EQ knobs (XI.2) — the console's `dsp.Eq`, so the
    /// strip's three bands mean exactly what they mean everywhere else.
    pub fn retEqOf(self: *const Knobs, u: Unit) dsp.Eq {
        return switch (u) {
            .delay => self.delay.ret_eq,
            .reverb => self.reverb.ret_eq,
            .chorus => self.chorus.ret_eq,
            .drive => self.drive.ret_eq,
        };
    }

    pub fn duckOf(self: *const Knobs, u: Unit) u8 {
        return switch (u) {
            .delay => self.delay.duck,
            .reverb => self.reverb.duck,
            .chorus => self.chorus.duck,
            .drive => self.drive.duck,
        };
    }
};

pub const RET_MIN_DB: f32 = -24.0;
pub const RET_MAX_DB: f32 = 12.0;

// ================================================== M33: the grid's sends
//
// THE LETTERS PAST Z. A send is a room knob, so it holds still for the
// whole song — until the GRID writes it, which is what makes an FX part
// of the arrangement instead of the mix. The command needed a free
// effect byte, and `Zxx` is not one: DUET has played it as IT's filter
// macro since I.3d and the `flt-*` oracle rows ride on it.
//
// **WHAT IS FREE, AND HOW IT WAS DECIDED.** IT's effect byte is masked
// `& 0x1f` by every loader, so `A..Z` spends 26 of 31 and five are
// left. `it/format.zig` carries the full finding: `$1C` is OpenMPT's
// `\`, `$1D` is a LIVE command over there (measured: `$64` silences
// the channel), and **`$1B`/`$1E`/`$1F` are inert at every parameter**.
// So three bytes carry four sends: the amount is 0..100 = seven bits,
// and the parameter's bit 7 picks which of a PAIR the cell means.
// `$1F` stays in reserve.
//
// **SD columns get their own two.** They are IT cells wearing the SW
// face (patedit's dialect), and the SW big-FX space is full — but
// `$17-$1B` are DEAD ALIASES of `$1C` in the real player, `$17` is
// already the small-FX escape, so `$18`/`$19` carry the pairs and
// `$1A`/`$1B` are the reserve. That is why the tables below differ:
// **the LETTER is the law and the byte is dialect-local**, exactly
// like the escape.
//
// **The SWM grid gets nothing** (m64's ruling): a `.swm` row is four
// bytes with no hole in them, and every one of them goes to a C64 that
// has never heard of a reverb.

/// What the grid calls each unit — the console's own send-row letters
/// (A DELAY · B REVERB · C CHORUS · D DRIVE), lowercased so a glance
/// cannot confuse them with IT's `Axx`-`Dxx`. The grid draws them in
/// their own colour for the same reason (m64, s66).
pub const SEND_LETTERS = itf.DUET_SEND_LETTERS;

/// The effect byte per unit on a plain IT column — declared where an
/// `.it` effect byte belongs (`it/format.zig`, which also spells it).
/// Two units share each byte and the parameter's bit 7 tells them
/// apart.
pub const IT_SEND_FX = [N_UNITS]u8{
    itf.DUET_SEND_FX[0], itf.DUET_SEND_FX[0],
    itf.DUET_SEND_FX[1], itf.DUET_SEND_FX[1],
};

/// ... and on an SD column, where the free bytes are the SW player's
/// dead aliases instead — ONE BYTE PER UNIT there (s123): the SD
/// dialect is typed as hex numbers, so `18`/`19`/`1A`/`1B` + the amount
/// are `a`/`b`/`c`/`d` by hand, the way every other SW command is
/// typed. (Until s123 SD borrowed IT's pair trick — two bytes and the
/// parameter's bit 7 — which no hand could set, so `b` and `d` had no
/// road on a SID column but the picker's door.) `$17-$1B` all alias
/// `$1C` FLSHIFT in the real player and the picker lists none of them;
/// `decodeSdFx` forks them off before the big-FX road.
pub const SD_SEND_FX = [N_UNITS]u8{ 0x18, 0x19, 0x1A, 0x1B };

/// The parameter's bit 7 = the second unit of the pair; bits 0-6 the
/// amount. Never drawn, never typed — see `it/format.zig`.
pub const SEND_PAIR = itf.DUET_SEND_PAIR;
pub const SEND_VAL = itf.DUET_SEND_VAL;

/// Which grid a cell came out of. The bytes fork here and nowhere else.
pub const Dialect = enum { it, sd };

fn sendTable(d: Dialect) [N_UNITS]u8 {
    return switch (d) {
        .it => IT_SEND_FX,
        .sd => SD_SEND_FX,
    };
}

pub fn sendFxByte(d: Dialect, u: Unit) u8 {
    return sendTable(d)[@intFromEnum(u)];
}

/// The parameter a send stores: the amount railed at the 0..100 the
/// console shows — and on an IT column the pair bit for `b`/`d`. An SD
/// parameter IS the amount, nothing else (the byte names the unit).
pub fn sendParam(d: Dialect, u: Unit, amount: u8) u8 {
    const pair: u8 = if (d == .it and @intFromEnum(u) & 1 != 0) SEND_PAIR else 0;
    return pair | @min(amount, SEND_MAX);
}

pub fn sendAmount(param: u8) u8 {
    return @min(param & SEND_VAL, SEND_MAX);
}

/// The unit this cell drives in this dialect, or null for "not one of
/// ours" — the one question the player, the grid, the picker and the
/// dumps all ask. On an IT column BOTH bytes are needed: the effect
/// names the pair and the parameter picks the half. On an SD column the
/// byte alone answers, and the parameter's bit 7 means nothing.
pub fn sendUnitOf(d: Dialect, fx_byte: u8, param: u8) ?Unit {
    if (fx_byte == 0) return null;
    const tbl = sendTable(d);
    for (tbl, 0..) |b, i| {
        if (b != fx_byte) continue;
        if (d == .sd) return @enumFromInt(i);
        const second = param & SEND_PAIR != 0;
        return @enumFromInt((i & ~@as(usize, 1)) + @intFromBool(second));
    }
    return null;
}

pub fn sendLetterOf(u: Unit) u8 {
    return SEND_LETTERS[@intFromEnum(u)];
}

/// The three-letter name the picker and the hint lines use.
pub fn unitName(u: Unit) []const u8 {
    return switch (u) {
        .delay => "DELAY",
        .reverb => "REVERB",
        .chorus => "CHORUS",
        .drive => "DRIVE",
    };
}

// -------------------------------------------------------- the automation

/// THE AUTOMATION LAYER (M33). A send written from the grid is a
/// PERFORMANCE, not an edit: it never touches `dsp.Room`, so M17's
/// ownership line holds exactly — the room stays the USER's, and what
/// the transport writes lives here, on top of it, until the transport
/// restarts.
///
/// Consequences worth having in one place:
///   - `^Z` has nothing to take back. The undoable act is the CELL
///     (scope `.pattern`) or the KNOB (scope `.mixer`); a performance is
///     neither.
///   - an offline render is deterministic: `restart()` clears every
///     override, so a bounce hears the same rows write the same values.
///   - the `.zon` never grows a fact nobody typed.
///
/// It is written by the AUDIO thread (at row time) and read by the audio
/// thread (the PCM mix and the chip render, both inside the same
/// callback). The UI only ever reads it, to show a moving number — hence
/// the plain bytes and the generation, not a lock.
pub const AUTO_NONE: u8 = 0xFF;
pub const AUTO_CHANNELS: usize = 64; // mirrors itf.MAX_CHANNELS
pub const AUTO_CHIPS: usize = 4; // mirrors engine.MAX_SIDS
pub const AUTO_DUST: usize = 4; // mirrors rig.MAX_DUST — DUST's four slots
pub const AUTO_DUSK: usize = 8; // mirrors rig.MAX_DUSK — DUSK's eight (XIV.f)

pub const Auto = struct {
    /// per IT channel — the strip a PCM column pours into
    chan: [AUTO_CHANNELS][N_UNITS]u8 = @splat(@splat(AUTO_NONE)),
    /// per CHIP — where an SD column's send lands, because reSID sums
    /// three voices into one output and a per-voice send would need a
    /// per-voice chip. Three columns share one knob; the last row to
    /// write it wins.
    chip: [AUTO_CHIPS][N_UNITS]u8 = @splat(@splat(AUTO_NONE)),
    /// XIII.e — per DUST SLOT. A SYN column has the simplest answer of
    /// the three: one column, one slot, one reSID instance, one strip.
    /// (A chip needs the sharing rule above because three SD columns
    /// pour into one output; a slot has no such crowd.)
    dust: [AUTO_DUST][N_UNITS]u8 = @splat(@splat(AUTO_NONE)),
    /// XIV.f — per DUSK SLOT, the same simple answer one bank over.
    dusk: [AUTO_DUSK][N_UNITS]u8 = @splat(@splat(AUTO_NONE)),
    /// bumped by every write, so a consumer that CACHES gains (the SID
    /// engine does) knows to re-read without polling 16 bytes a span.
    gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// Is anything overridden at all? One hoisted bool: a song with no
    /// send commands never pays for the layer.
    any: bool = false,

    pub fn clear(self: *Auto) void {
        self.chan = @splat(@splat(AUTO_NONE));
        self.chip = @splat(@splat(AUTO_NONE));
        self.dust = @splat(@splat(AUTO_NONE));
        self.dusk = @splat(@splat(AUTO_NONE));
        self.any = false;
        _ = self.gen.fetchAdd(1, .release);
    }

    pub fn setChan(self: *Auto, ci: usize, u: Unit, val: u8) void {
        if (ci >= AUTO_CHANNELS) return;
        self.chan[ci][@intFromEnum(u)] = @min(val, SEND_MAX);
        self.any = true;
        _ = self.gen.fetchAdd(1, .release);
    }

    pub fn setChip(self: *Auto, chip: usize, u: Unit, val: u8) void {
        if (chip >= AUTO_CHIPS) return;
        self.chip[chip][@intFromEnum(u)] = @min(val, SEND_MAX);
        self.any = true;
        _ = self.gen.fetchAdd(1, .release);
    }

    pub fn setDust(self: *Auto, slot: usize, u: Unit, val: u8) void {
        if (slot >= AUTO_DUST) return;
        self.dust[slot][@intFromEnum(u)] = @min(val, SEND_MAX);
        self.any = true;
        _ = self.gen.fetchAdd(1, .release);
    }

    pub fn setDusk(self: *Auto, slot: usize, u: Unit, val: u8) void {
        if (slot >= AUTO_DUSK) return;
        self.dusk[slot][@intFromEnum(u)] = @min(val, SEND_MAX);
        self.any = true;
        _ = self.gen.fetchAdd(1, .release);
    }

    /// The amounts a strip actually plays: the grid's where it wrote
    /// one, the console's everywhere else. THE one derivation — the
    /// mixer, the engine and the page all go through it.
    pub fn amountsChan(self: *const Auto, ci: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
        if (ci >= AUTO_CHANNELS) return room;
        return merge(self.chan[ci], room);
    }

    pub fn amountsChip(self: *const Auto, chip: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
        if (chip >= AUTO_CHIPS) return room;
        return merge(self.chip[chip], room);
    }

    pub fn amountsDust(self: *const Auto, slot: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
        if (slot >= AUTO_DUST) return room;
        return merge(self.dust[slot], room);
    }

    pub fn amountsDusk(self: *const Auto, slot: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
        if (slot >= AUTO_DUSK) return room;
        return merge(self.dusk[slot], room);
    }

    fn merge(over: [N_UNITS]u8, room: [N_UNITS]u8) [N_UNITS]u8 {
        var out = room;
        for (over, 0..) |o, i| {
            if (o != AUTO_NONE) out[i] = o;
        }
        return out;
    }
};

/// A strip's amounts with an OPTIONAL automation layer folded in — the
/// null case is every path that has no transport (unit tests, the
/// standalone renders), and it is the M32 code exactly.
pub fn autoChan(a: ?*const Auto, ci: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
    const auto = a orelse return room;
    if (!auto.any) return room;
    return auto.amountsChan(ci, room);
}

pub fn autoChip(a: ?*const Auto, chip: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
    const auto = a orelse return room;
    if (!auto.any) return room;
    return auto.amountsChip(chip, room);
}

pub fn autoDust(a: ?*const Auto, slot: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
    const auto = a orelse return room;
    if (!auto.any) return room;
    return auto.amountsDust(slot, room);
}

pub fn autoDusk(a: ?*const Auto, slot: usize, room: [N_UNITS]u8) [N_UNITS]u8 {
    const auto = a orelse return room;
    if (!auto.any) return room;
    return auto.amountsDusk(slot, room);
}

/// A strip's four send amounts as GAINS, with the units that are not
/// live zeroed out — so "does this strip need a tap at all" is one
/// question asked once at load time, not per sample.
pub fn gainsOf(amounts: [N_UNITS]u8, k: *const Knobs) [N_UNITS]f32 {
    var g: [N_UNITS]f32 = @splat(0);
    inline for (.{ Unit.delay, Unit.reverb, Unit.chorus, Unit.drive }) |u| {
        const i = @intFromEnum(u);
        if (k.isOn(u) and amounts[i] > 0)
            g[i] = @as(f32, @floatFromInt(@min(amounts[i], SEND_MAX))) / 100.0;
    }
    return g;
}

/// Is ANY unit armed? The one question that decides whether a rack
/// needs to exist at all — a send dialed into a bypassed unit is inert,
/// so a session that never armed one allocates nothing and taps nothing.
pub fn anyLive(k: *const Knobs) bool {
    return k.delay.on or k.reverb.on or k.chorus.on or k.drive.on;
}

pub fn anyGain(g: [N_UNITS]f32) bool {
    for (g) |v| {
        if (v > 0) return true;
    }
    return false;
}

// ============================================================== the taps
//
/// The four buses, sliced to run PARALLEL to the buffer a renderer was
/// handed. An EMPTY slice means that unit is not live, which is the
/// same test as "do not tap" — so a bypassed rack costs one branch.
pub const Taps = struct {
    bus: [N_UNITS][]f32 = @splat(&.{}),
    /// any unit live at all (hoisted so a hot loop asks once)
    any: bool = false,

    pub fn none() Taps {
        return .{};
    }

    /// The same taps, narrowed to a sub-span at `off` frames in.
    pub fn sub(self: Taps, off_frames: usize, n_frames: usize) Taps {
        if (!self.any) return .{};
        var out = Taps{ .any = true };
        for (self.bus, 0..) |b, i| {
            if (b.len == 0) continue;
            const a = off_frames * 2;
            const z = @min(b.len, a + n_frames * 2);
            if (a >= z) continue;
            out.bus[i] = b[a..z];
        }
        return out;
    }

    /// Add `src` (interleaved stereo, the strip's own contribution)
    /// into every live bus at that strip's send amount. `gains` is the
    /// strip's four send gains — 0 for a unit it does not feed.
    pub fn addStrip(self: Taps, src: []const f32, gains: [N_UNITS]f32) void {
        if (!self.any) return;
        for (self.bus, gains) |b, g| {
            if (g <= 0 or b.len == 0) continue;
            const n = @min(b.len, src.len);
            for (b[0..n], src[0..n]) |*d, s| d.* += s * g;
        }
    }
};

// ========================================================== the plumbing

/// A one-pole tilt: FLAT passes, LP darkens, HP thins. One knob walks
/// -50..0..+50 across all three, so the cell can hold a signed number
/// and still mean something at every stop.
pub const Tilt = struct {
    mode: enum { flat, lp, hp } = .flat,
    a: f32 = 1,
    z: f32 = 0,

    pub fn set(self: *Tilt, tone: i8, rate: f32) void {
        if (tone == 0) {
            self.mode = .flat;
            return;
        }
        const amt = @abs(@as(f32, @floatFromInt(tone))) / 50.0;
        const hz: f32 = if (tone < 0)
            16000.0 * std.math.pow(f32, 700.0 / 16000.0, amt) // darker
        else
            30.0 * std.math.pow(f32, 1500.0 / 30.0, amt); // thinner
        self.mode = if (tone < 0) .lp else .hp;
        self.a = onePole(hz, rate);
    }

    pub inline fn step(self: *Tilt, x: f32) f32 {
        switch (self.mode) {
            .flat => return x,
            .lp => {
                self.z += self.a * (x - self.z);
                return self.z;
            },
            .hp => {
                self.z += self.a * (x - self.z);
                return x - self.z;
            },
        }
    }

    pub fn reset(self: *Tilt) void {
        self.z = 0;
    }
};

/// One-pole coefficient for a corner frequency (1 = transparent).
fn onePole(hz: f32, rate: f32) f32 {
    if (hz >= rate * 0.45) return 1.0;
    return std.math.clamp(
        1.0 - @exp(-2.0 * std.math.pi * hz / rate),
        0.0,
        1.0,
    );
}

/// Denormal parking, dsp.zig's own floor.
const FLUSH: f32 = 1e-20;

inline fn flush(v: f32) f32 {
    return if (@abs(v) < FLUSH) 0 else v;
}

/// A ring buffer read `d` frames back with linear interpolation — the
/// modulated reads (chorus voices, the plate's wandering lines) need
/// the fraction or they zipper.
inline fn readFrac(buf: []const f32, w: usize, d: f32) f32 {
    const cap = buf.len;
    const di = @floor(d);
    const fr = d - di;
    var back: usize = @intFromFloat(di);
    if (back >= cap) back = cap - 1;
    var a = w + cap - back;
    while (a >= cap) a -= cap;
    var b = a + cap - 1;
    while (b >= cap) b -= cap;
    return buf[a] * (1.0 - fr) + buf[b] * fr;
}

/// ... and the integer twin (the plate's unmodulated lines).
inline fn readAt(buf: []const f32, w: usize, d: usize) f32 {
    const cap = buf.len;
    var a = w + cap - @min(d, cap - 1);
    while (a >= cap) a -= cap;
    return buf[a];
}

/// One Schroeder allpass, fixed length — the diffusers.
fn Allpass(comptime N: usize) type {
    return struct {
        buf: [N]f32 = @splat(0),
        w: usize = 0,

        const Self = @This();

        pub inline fn step(self: *Self, x: f32, g: f32) f32 {
            const z = self.buf[self.w];
            const v = x - g * z;
            self.buf[self.w] = flush(v);
            self.w += 1;
            if (self.w == N) self.w = 0;
            return z + g * v;
        }

        pub fn reset(self: *Self) void {
            @memset(&self.buf, 0); // XXIX.B2: never a constant of the line
            self.w = 0;
        }
    };
}

// =============================================================== DELAY
//
// Two lines, three characters. MONO puts both taps in the middle, WIDE
// runs the right line at three quarters of the left one's time so the
// repeats interleave, and PING is the bounce: the echo lands left,
// then right, then left, and WIDTH says how far apart those two sides
// sit. The feedback runs through a TILT, which is what makes a long
// echo fade into the dark instead of piling up.

pub const DELAY_CAP: usize = 96_000; // 2.0 s at 48 kHz

pub const DelayUnit = struct {
    buf: [2][DELAY_CAP]f32 = @splat(@splat(0)),
    w: usize = 0,
    len_l: usize = 24_000,
    len_r: usize = 24_000,
    fb: f32 = 0,
    hop: f32 = 0, // PING's per-bounce gain (sqrt of a round trip)
    mode: DelayMode = .ping,
    gl: f32 = 1, // the L tap's own L/R gains (WIDTH)
    gr: f32 = 0,
    tone: [2]Tilt = @splat(.{}),

    pub fn config(self: *DelayUnit, rate: u32, k: *const Delay, row_frames: f32) void {
        const r: f32 = @floatFromInt(rate);
        const frames: f32 = if (k.sync and row_frames > 1)
            row_frames * @as(f32, @floatFromInt(k.rows2)) * 0.5
        else
            r * @as(f32, @floatFromInt(k.ms)) / 1000.0;
        const n: usize = @intFromFloat(std.math.clamp(frames, 2.0, @as(f32, DELAY_CAP - 2)));
        self.len_l = n;
        self.len_r = if (k.mode == .wide) @max(n * 3 / 4, 2) else n;
        self.mode = k.mode;
        self.fb = @as(f32, @floatFromInt(@min(k.fdbk, 95))) / 100.0;
        self.hop = @sqrt(self.fb);
        const w = @as(f32, @floatFromInt(@min(k.width, 100))) / 100.0;
        self.gl = 0.5 + 0.5 * w;
        self.gr = 0.5 - 0.5 * w;
        for (&self.tone) |*tl| tl.set(k.tone, r);
    }

    pub fn reset(self: *DelayUnit) void {
        // XXIX.B2: the 768 KB of line cleared through the pointer — an
        // assignment from `@splat` copies a constant image of its size
        @memset(std.mem.asBytes(&self.buf), 0);
        self.w = 0;
        for (&self.tone) |*tl| tl.reset();
    }

    /// In place: the bus arrives as the send sum, and leaves as the
    /// echo. 100 % wet — the RETURN knob is the only level here.
    pub fn process(self: *DelayUnit, bus: []f32) void {
        var i: usize = 0;
        while (i + 1 < bus.len) : (i += 2) {
            const in_l = bus[i];
            const in_r = bus[i + 1];
            const rl = readAt(&self.buf[0], self.w, self.len_l);
            const rr = readAt(&self.buf[1], self.w, self.len_r);
            switch (self.mode) {
                .ping => {
                    // the bounce: what came back on the right feeds the
                    // left line, and the left feeds the right — so one
                    // hit walks L, R, L, R at one TIME apart
                    self.buf[0][self.w] = flush((in_l + in_r) * 0.5 +
                        self.tone[0].step(rr) * self.hop);
                    self.buf[1][self.w] = flush(self.tone[1].step(rl) * self.hop);
                },
                .mono, .wide => {
                    self.buf[0][self.w] = flush(in_l + self.tone[0].step(rl) * self.fb);
                    self.buf[1][self.w] = flush(in_r + self.tone[1].step(rr) * self.fb);
                },
            }
            self.w += 1;
            if (self.w == DELAY_CAP) self.w = 0;
            bus[i] = rl * self.gl + rr * self.gr;
            bus[i + 1] = rr * self.gl + rl * self.gr;
        }
    }
};

// ============================================================== REVERB
//
// A four-line feedback delay network with a Householder matrix: the
// textbook Jot/Stautner-Puckette topology, which is the one you can
// reason about — an orthogonal mixing matrix times a gain under 1 is
// unconditionally stable, and the per-line gain is solved straight
// from the RT60 you asked for. Four input allpasses smear the attack,
// one damping pole per line takes the highs out of the tail, and two
// of the four lines WANDER a few samples so the tail never rings on
// one note (the difference between a plate and a drainpipe).

const RV_LINES = 4;
/// Coprime line lengths at PLATE size, 48 kHz — 25 to 52 ms.
const RV_BASE = [RV_LINES]usize{ 1181, 1657, 2069, 2503 };
const RV_CAP: usize = 4400; // HALL (x1.7) plus the wander's margin
const RV_PRE_CAP: usize = 9600; // 200 ms of pre-delay
const RV_DIFF_G = [4]f32{ 0.70, 0.70, 0.625, 0.625 };

pub const PlateUnit = struct {
    ap0: Allpass(229) = .{},
    ap1: Allpass(173) = .{},
    ap2: Allpass(611) = .{},
    ap3: Allpass(447) = .{},
    pre: [RV_PRE_CAP]f32 = @splat(0),
    pre_w: usize = 0,
    pre_len: usize = 0,
    line: [RV_LINES][RV_CAP]f32 = @splat(@splat(0)),
    lw: usize = 0,
    llen: [RV_LINES]usize = RV_BASE,
    g: [RV_LINES]f32 = @splat(0),
    damp_z: [RV_LINES]f32 = @splat(0),
    damp_a: f32 = 1,
    hp_z: f32 = 0,
    hp_a: f32 = 0,
    lfo: [2]f32 = .{ 0, 0.25 },
    lfo_inc: [2]f32 = .{ 0, 0 },
    wide: f32 = 1,

    pub fn config(self: *PlateUnit, rate: u32, k: *const Reverb) void {
        const r: f32 = @floatFromInt(rate);
        const scale: f32 = switch (k.space) {
            .room => 0.55,
            .plate => 1.0,
            .hall => 1.7,
        };
        // RT60 0.25 s .. 12 s, and the per-line gain that delivers it
        const rt60 = 0.25 * std.math.pow(
            f32,
            48.0,
            @as(f32, @floatFromInt(@min(k.decay, 100))) / 100.0,
        );
        for (&self.llen, RV_BASE, 0..) |*dst, base, i| {
            const n: usize = @intFromFloat(@as(f32, @floatFromInt(base)) * scale);
            dst.* = std.math.clamp(n, 64, RV_CAP - 8);
            const l: f32 = @floatFromInt(dst.*);
            self.g[i] = @min(std.math.pow(f32, 10.0, -3.0 * l / (r * rt60)), 0.9995);
        }
        self.damp_a = if (k.damp == 0) 1.0 else onePole(
            18000.0 * std.math.pow(
                f32,
                700.0 / 18000.0,
                @as(f32, @floatFromInt(@min(k.damp, 100))) / 100.0,
            ),
            r,
        );
        self.hp_a = onePole(
            20.0 + 380.0 * @as(f32, @floatFromInt(@min(k.locut, 100))) / 100.0,
            r,
        );
        self.pre_len = @min(
            @as(usize, @intFromFloat(r * @as(f32, @floatFromInt(k.pre_ms)) / 1000.0)),
            RV_PRE_CAP - 2,
        );
        self.lfo_inc = .{ 0.71 / r, 1.13 / r };
        self.wide = @as(f32, @floatFromInt(@min(k.width, 100))) / 100.0;
    }

    pub fn reset(self: *PlateUnit) void {
        self.ap0.reset();
        self.ap1.reset();
        self.ap2.reset();
        self.ap3.reset();
        @memset(&self.pre, 0); // XXIX.B2: DelayUnit.reset's law
        self.pre_w = 0;
        @memset(std.mem.asBytes(&self.line), 0);
        self.lw = 0;
        self.damp_z = @splat(0);
        self.hp_z = 0;
        self.lfo = .{ 0, 0.25 };
    }

    pub fn process(self: *PlateUnit, bus: []f32) void {
        var i: usize = 0;
        while (i + 1 < bus.len) : (i += 2) {
            // one mono feed — a plate has one input, and summing here
            // is what keeps the tail from wandering with the source
            var x = (bus[i] + bus[i + 1]) * 0.5;
            // pre-delay
            self.pre[self.pre_w] = flush(x);
            x = readAt(&self.pre, self.pre_w, self.pre_len);
            self.pre_w += 1;
            if (self.pre_w == RV_PRE_CAP) self.pre_w = 0;
            // keep the bottom out of the tank (one-pole high pass)
            self.hp_z += self.hp_a * (x - self.hp_z);
            x -= self.hp_z;
            // input diffusion
            x = self.ap0.step(x, RV_DIFF_G[0]);
            x = self.ap1.step(x, RV_DIFF_G[1]);
            x = self.ap2.step(x, RV_DIFF_G[2]);
            x = self.ap3.step(x, RV_DIFF_G[3]);
            // the tank: read, damp, mix, write
            var v: [RV_LINES]f32 = undefined;
            for (&v, 0..) |*dst, li| {
                const base: f32 = @floatFromInt(self.llen[li]);
                dst.* = if (li == 0 or li == 2) blk: {
                    const ph = self.lfo[li / 2];
                    const mod = 3.0 * @sin(2.0 * std.math.pi * ph);
                    break :blk readFrac(&self.line[li], self.lw, base + mod);
                } else readAt(&self.line[li], self.lw, self.llen[li]);
                self.damp_z[li] += self.damp_a * (dst.* - self.damp_z[li]);
                dst.* = self.damp_z[li];
            }
            // Householder: y_i = x_i - (2/N) * sum(x) — orthogonal, so
            // the only thing that decides the tail is the line gain
            const s = 0.5 * (v[0] + v[1] + v[2] + v[3]);
            for (0..RV_LINES) |li| {
                self.line[li][self.lw] = flush(x + (v[li] - s) * self.g[li]);
            }
            self.lw += 1;
            if (self.lw == RV_CAP) self.lw = 0;
            for (&self.lfo, self.lfo_inc) |*p, inc| {
                p.* += inc;
                if (p.* >= 1.0) p.* -= 1.0;
            }
            const l = 0.5 * (v[0] + v[2]);
            const r = 0.5 * (v[1] + v[3]);
            const mid = (l + r) * 0.5;
            const side = (l - r) * 0.5 * self.wide;
            bus[i] = mid + side;
            bus[i + 1] = mid - side;
        }
    }
};

// ============================================================== CHORUS
//
// Two to four modulated taps off one mono feed, each with its own LFO
// phase and its own place in the stereo field. Feedback turns it into
// a flanger on the way (negative feedback is the hollow one), which is
// why the knob is signed.

const CH_CAP: usize = 2400; // 50 ms — base 15 ms plus 10 ms of sweep
const CH_BASE_MS: f32 = 15.0;

pub const ChorusUnit = struct {
    line: [4][CH_CAP]f32 = @splat(@splat(0)),
    w: usize = 0,
    base: f32 = 720,
    depth: f32 = 0,
    voices: u8 = 3,
    fb: f32 = 0,
    pan: [4][2]f32 = @splat(.{ 1, 1 }),
    lfo: [4]f32 = .{ 0, 0.25, 0.5, 0.75 },
    inc: f32 = 0,
    tone: Tilt = .{},

    pub fn config(self: *ChorusUnit, rate: u32, k: *const Chorus) void {
        const r: f32 = @floatFromInt(rate);
        self.voices = std.math.clamp(k.voices, 2, 4);
        self.base = r * CH_BASE_MS / 1000.0;
        self.depth = r * 10.0 / 1000.0 *
            @as(f32, @floatFromInt(@min(k.depth, 100))) / 100.0;
        // 0.05 .. 8 Hz, exponential — the slow half is where a chorus
        // lives and the fast end is the vibrato joke
        const hz = 0.05 * std.math.pow(
            f32,
            160.0,
            @as(f32, @floatFromInt(@min(k.rate, 100))) / 100.0,
        );
        self.inc = hz / r;
        self.fb = @as(f32, @floatFromInt(std.math.clamp(k.fdbk, -95, 95))) / 100.0;
        const sp = @as(f32, @floatFromInt(@min(k.spread, 100))) / 100.0;
        for (0..4) |vi| {
            // -1 .. +1 across the live voices, narrowed by SPREAD
            const n: f32 = @floatFromInt(@max(self.voices - 1, 1));
            const p = (2.0 * @as(f32, @floatFromInt(vi)) / n - 1.0) * sp;
            const th = (std.math.clamp(p, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
            self.pan[vi] = .{ @cos(th) * std.math.sqrt2, @sin(th) * std.math.sqrt2 };
        }
        self.tone.set(k.tone, r);
    }

    pub fn reset(self: *ChorusUnit) void {
        @memset(std.mem.asBytes(&self.line), 0); // XXIX.B2: DelayUnit.reset's law
        self.w = 0;
        self.lfo = .{ 0, 0.25, 0.5, 0.75 };
        self.tone.reset();
    }

    pub fn process(self: *ChorusUnit, bus: []f32) void {
        const nv = self.voices;
        const norm = 1.0 / @as(f32, @floatFromInt(nv));
        var i: usize = 0;
        while (i + 1 < bus.len) : (i += 2) {
            const x = (bus[i] + bus[i + 1]) * 0.5;
            var l: f32 = 0;
            var r: f32 = 0;
            var vi: usize = 0;
            while (vi < nv) : (vi += 1) {
                const d = self.base + self.depth *
                    (0.5 + 0.5 * @sin(2.0 * std.math.pi * self.lfo[vi]));
                const y = readFrac(&self.line[vi], self.w, d);
                self.line[vi][self.w] = flush(x + self.tone.step(y) * self.fb);
                l += y * self.pan[vi][0];
                r += y * self.pan[vi][1];
                self.lfo[vi] += self.inc;
                if (self.lfo[vi] >= 1.0) self.lfo[vi] -= 1.0;
            }
            self.w += 1;
            if (self.w == CH_CAP) self.w = 0;
            bus[i] = l * norm;
            bus[i + 1] = r * norm;
        }
    }
};

// =============================================================== DRIVE
//
// A waveshaper on a bus. Every shape is BOUNDED at +-1 by construction,
// so the unit cannot run away however hard it is driven; what changes
// with DRIVE is how much of the signal lives up against that wall. The
// output carries a mild compensation (about a third of the drive back
// off) so turning the knob makes it dirtier rather than four times
// louder.

pub const DriveUnit = struct {
    gain: f32 = 1,
    trim: f32 = 1,
    shape: Shape = .soft,
    q: f32 = 128, // CRUSH quantizer steps
    hold: u8 = 1, // CRUSH sample-and-hold divisor
    held: [2]f32 = .{ 0, 0 },
    held_n: u8 = 0,
    tone: Tilt = .{},

    pub fn config(self: *DriveUnit, rate: u32, k: *const Drive) void {
        const db = 36.0 * @as(f32, @floatFromInt(@min(k.drive, 100))) / 100.0;
        self.gain = dsp.dbToLin(db);
        self.trim = dsp.dbToLin(-db * 0.35);
        self.shape = k.shape;
        self.q = std.math.pow(f32, 2.0, @as(f32, @floatFromInt(
            std.math.clamp(k.bits, 1, 16),
        )) - 1.0);
        self.hold = std.math.clamp(k.rate_div, 1, 64);
        self.tone.set(k.tone, @floatFromInt(rate));
    }

    pub fn reset(self: *DriveUnit) void {
        self.held = .{ 0, 0 };
        self.held_n = 0;
        self.tone.reset();
    }

    inline fn shapeOne(self: *DriveUnit, x: f32) f32 {
        const d = x * self.gain;
        return switch (self.shape) {
            .soft => std.math.tanh(d),
            .hard => std.math.clamp(d, -1.0, 1.0),
            .fold => blk: {
                var y = d;
                var it: u8 = 0;
                while ((y > 1.0 or y < -1.0) and it < 8) : (it += 1) {
                    y = if (y > 1.0) 2.0 - y else -2.0 - y;
                }
                break :blk std.math.clamp(y, -1.0, 1.0);
            },
            .crush => blk: {
                const c = std.math.clamp(d, -1.0, 1.0);
                break :blk @round(c * self.q) / self.q;
            },
        };
    }

    pub fn process(self: *DriveUnit, bus: []f32) void {
        var i: usize = 0;
        while (i + 1 < bus.len) : (i += 2) {
            var l = self.shapeOne(bus[i]);
            var r = self.shapeOne(bus[i + 1]);
            if (self.shape == .crush and self.hold > 1) {
                if (self.held_n == 0) {
                    self.held = .{ l, r };
                    self.held_n = self.hold;
                }
                self.held_n -= 1;
                l = self.held[0];
                r = self.held[1];
            }
            bus[i] = self.tone.step(l) * self.trim;
            bus[i + 1] = r * self.trim;
        }
    }
};

// ============================================================ the ducker
//
// The other half of I.3f's dream: the returns bow out of the way while
// the dry mix is loud. One envelope keyed off the DRY bus serves every
// unit — they only differ in how deep they bow — and DUCK 0 skips the
// whole thing, so an un-ducked return is exactly the return.

pub const DUCK_THR_DB: f32 = -30.0;
const DUCK_ATK_MS: f32 = 5.0;
const DUCK_REL_MS: f32 = 150.0;

pub const Ducker = struct {
    env: f32 = 0,
    a_atk: f32 = 0,
    a_rel: f32 = 0,

    pub fn config(self: *Ducker, rate: u32) void {
        const r: f32 = @floatFromInt(rate);
        self.a_atk = @exp(-1.0 / (DUCK_ATK_MS * 0.001 * r));
        self.a_rel = @exp(-1.0 / (DUCK_REL_MS * 0.001 * r));
    }

    /// Fill `over` with how many dB the dry mix stands above the duck
    /// threshold, per frame (0 where it is under). Reads `dry` only.
    pub fn key(self: *Ducker, dry: []const f32, over: []f32) void {
        var e = self.env;
        var i: usize = 0;
        while (i + 1 < dry.len and i / 2 < over.len) : (i += 2) {
            const peak = @max(@abs(dry[i]), @abs(dry[i + 1]));
            const a = if (peak > e) self.a_atk else self.a_rel;
            e = a * e + (1.0 - a) * peak;
            const db = if (e < 1e-6) -120.0 else 8.685889638065036 * @log(e);
            over[i / 2] = @max(db - DUCK_THR_DB, 0);
        }
        self.env = flush(e);
    }
};

// ============================================================= the rack
//
/// THE FX RACK — the buses, the four units, the returns. One owner per
/// bus of audio: the live callback holds one, an offline render holds
/// its own. It is wired to the Room like every other room stage, and
/// to the transport's CLOCK so the delay can count in rows.
pub const FxRack = struct {
    room: ?*const dsp.Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    seen: u32 = std.math.maxInt(u32),
    rate: u32 = FX_RATE,
    /// The player's `snapshot` word (tempo<<56 | speed<<48 | ...), or
    /// null when nothing with an IT clock is playing — then SYNC falls
    /// back to the tune-less default and the page says so.
    clock: ?*const atomic64.Value(u64) = null,

    bus: [N_UNITS][FX_SPAN * 2]f32 = @splat(@splat(0)),
    /// frames the buses currently hold (set by `begin`)
    span: usize = 0,
    live: [N_UNITS]bool = @splat(false),
    ret: [N_UNITS]dsp.GainRamp = @splat(.{}),
    ret_tgt: [N_UNITS]f32 = @splat(1),
    /// THE RETURN STRIPS' EQ (XI.2): the console's own 3-band, one per
    /// return, AHEAD of the return gain — M17's signal path, where a
    /// strip's EQ sits before its fader.
    ret_eq: [N_UNITS]dsp.Eq3 = @splat(.{}),
    duck_depth: [N_UNITS]f32 = @splat(0),
    to_rev: f32 = 0,

    delay: DelayUnit = .{},
    plate: PlateUnit = .{},
    chorus: ChorusUnit = .{},
    drive: DriveUnit = .{},
    ducker: Ducker = .{},
    duck_scratch: [FX_SPAN]f32 = @splat(0),

    /// SOLO THE RETURNS (a glance, never saved): hear the wet alone
    /// while dialing. The dry is dropped at the rack, so the sends
    /// still feed the units — that is what makes it an audition and
    /// not a mute.
    ///
    /// XI.2 made it a MASK, one bit per unit: 0 = the whole mix, and
    /// any bit set drops the dry and returns only the units named. The
    /// group audition (`s` on a unit's knobs) is the mask with all four
    /// bits, so the console's two solo gestures are ONE state and can
    /// never disagree.
    solo: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// ... and the returns' MUTES, the same shape. A muted return is
    /// dropped AT THE MIX while its unit keeps running and keeps its
    /// tail — which is exactly what a bypass is not. Solo does not
    /// override it (the console's own composition, `publishMixMasks`).
    mute: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Per unit: what went IN (the send sum) and what came BACK, as
    /// f32 bits, max-accumulated — the chip peaks' publish pattern.
    in_pub: [N_UNITS]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    ret_pub: [N_UNITS]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    /// The delay's resolved time in frames, published for the page's
    /// readout (a number has to say what it is relative to — s64).
    time_pub: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Build the rack IN PLACE (XXIX.B2): 1.2 MB of buses and lines
    /// through the pointer, every field its declared default — never
    /// `rack.* = .{}`, which copies a constant image of the whole rack
    /// (its `seen` and `ret_tgt` defaults are not zero, so even
    /// ReleaseFast kept all 1,216,884 bytes of it).
    pub fn init(self: *FxRack) void {
        inplace.init(self, .{});
    }

    pub fn wire(
        self: *FxRack,
        room: *const dsp.Room,
        gen: *const std.atomic.Value(u32),
        rate: u32,
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.rate = rate;
        self.seen = std.math.maxInt(u32);
        self.ducker.config(rate);
    }

    /// Offline render start: no tail from a previous life, so a render
    /// of the same song is the same bytes.
    pub fn reset(self: *FxRack) void {
        self.seen = std.math.maxInt(u32);
        self.span = 0;
        self.live = @splat(false);
        self.ret = @splat(.{});
        for (&self.ret_eq) |*e| e.resetState();
        self.delay.reset();
        self.plate.reset();
        self.chorus.reset();
        self.drive.reset();
        self.ducker.env = 0;
        for (&self.in_pub) |*p| p.store(0, .monotonic);
        for (&self.ret_pub) |*p| p.store(0, .monotonic);
    }

    /// Samples per ROW off the live transport word (0 = no clock).
    fn rowFrames(self: *const FxRack) f32 {
        const w = if (self.clock) |c| c.load(.monotonic) else 0;
        const tempo: u32 = @intCast((w >> 56) & 0xff);
        const speed: u32 = @intCast((w >> 48) & 0xff);
        if (tempo < 32 or speed == 0) {
            // no song clock: IT's own defaults, so a `.swm`-only or
            // stopped session still has a musical echo
            return @as(f32, @floatFromInt(self.rate)) * 5.0 * 6.0 / (2.0 * 125.0);
        }
        return @as(f32, @floatFromInt(self.rate)) * 5.0 *
            @as(f32, @floatFromInt(speed)) / (2.0 * @as(f32, @floatFromInt(tempo)));
    }

    fn loadRoom(self: *FxRack) void {
        const r = self.room orelse return;
        const k = &r.fx;
        const rows = self.rowFrames();
        inline for (.{ Unit.delay, Unit.reverb, Unit.chorus, Unit.drive }) |u| {
            const i = @intFromEnum(u);
            const was = self.live[i];
            self.live[i] = k.isOn(u);
            self.ret_tgt[i] = dsp.dbToLin(std.math.clamp(
                k.retDb(u),
                RET_MIN_DB,
                RET_MAX_DB,
            ));
            if (!was and self.live[i]) self.ret[i].snap(self.ret_tgt[i]);
            self.duck_depth[i] = @as(f32, @floatFromInt(@min(k.duckOf(u), 100))) / 100.0;
            const req = k.retEqOf(u);
            self.ret_eq[i].config(self.rate, &req);
        }
        self.delay.config(self.rate, &k.delay, rows);
        self.plate.config(self.rate, &k.reverb);
        self.chorus.config(self.rate, &k.chorus);
        self.drive.config(self.rate, &k.drive);
        self.to_rev = @as(f32, @floatFromInt(@min(k.delay.to_rev, 100))) / 100.0;
        self.time_pub.store(@intCast(self.delay.len_l), .monotonic);
        // arming a unit from cold starts it EMPTY: nothing rang into a
        // stage that was not audible (the Eq3/Compressor rule)
        if (self.live[@intFromEnum(Unit.delay)] == false) self.delay.reset();
    }

    /// Callback start, BEFORE the renderers: refresh the knobs and
    /// clear exactly the frames this buffer will use. Returns whether
    /// anything is live at all (the callers hoist it).
    pub fn begin(self: *FxRack, frames: usize) bool {
        if (self.room_gen) |g| {
            const gen = g.load(.acquire);
            if (gen != self.seen) {
                self.seen = gen;
                self.loadRoom();
            } else if (self.room) |r| {
                // the tempo can move with no knob touched at all
                if (r.fx.delay.on and r.fx.delay.sync)
                    self.delay.config(self.rate, &r.fx.delay, self.rowFrames());
            }
        }
        // an oversized buffer is not a crash: the rack sits this one
        // out whole rather than write past its bus
        if (frames > FX_SPAN) {
            self.span = 0;
            return false;
        }
        var any = false;
        for (self.live, 0..) |on, i| {
            if (!on) continue;
            any = true;
            @memset(self.bus[i][0 .. frames * 2], 0);
        }
        // NOTHING ARMED IS NOTHING AT ALL: span 0 makes `taps` empty and
        // `process` an immediate return, so the whole rack costs one
        // atomic load per callback while the room is virgin.
        self.span = if (any) frames else 0;
        return any;
    }

    /// The taps a renderer holding `out` at `base` frames into the
    /// callback's buffer should write through.
    pub fn taps(self: *FxRack, base: usize, frames: usize) Taps {
        if (self.span == 0) return .{};
        var out = Taps{};
        const a = base * 2;
        const z = @min((base + frames) * 2, self.span * 2);
        if (a >= z) return .{};
        for (self.live, 0..) |on, i| {
            if (!on) continue;
            out.bus[i] = self.bus[i][a..z];
            out.any = true;
        }
        return out;
    }

    fn pubMax(slot: *std.atomic.Value(u32), v: f32) void {
        const old: f32 = @bitCast(slot.load(.monotonic));
        if (v > old) slot.store(@bitCast(v), .monotonic);
    }

    /// After both renderers, before the master chain: run each live
    /// unit over its bus and return the wet into `out`.
    pub fn process(self: *FxRack, out: []f32) void {
        if (self.span == 0) return;
        const n = @min(out.len, self.span * 2);
        if (n == 0) return;
        // the ducker's key is the DRY mix, so it is read before a
        // single return lands
        var ducking = false;
        for (self.live, self.duck_depth) |on, d| ducking = ducking or (on and d > 0);
        if (ducking) self.ducker.key(out[0..n], self.duck_scratch[0 .. n / 2]);

        // THE RETURN STRIPS' two glances (XI.2). Solo is an audition:
        // the DRY goes, the sends keep feeding, and only the soloed
        // returns come back. Mute drops a return with the dry intact.
        // A muted return that is also soloed stays muted — the console's
        // own composition (`publishMixMasks`), so the two rows never
        // argue about which wins.
        const solo_mask = self.solo.load(.monotonic);
        const mute_mask = self.mute.load(.monotonic);
        if (solo_mask != 0) @memset(out[0..n], 0);

        inline for (.{ Unit.delay, Unit.reverb, Unit.chorus, Unit.drive }) |u| {
            const i = @intFromEnum(u);
            if (self.live[i]) {
                const bus = self.bus[i][0..n];
                var in_peak: f32 = 0;
                for (bus) |s| in_peak = @max(in_peak, @abs(s));
                pubMax(&self.in_pub[i], in_peak);
                switch (u) {
                    .delay => {
                        self.delay.process(bus);
                        // the echo pours into the reverb BEFORE the
                        // tank runs — the classic pairing, one knob
                        if (self.to_rev > 0 and self.live[@intFromEnum(Unit.reverb)]) {
                            const rv = self.bus[@intFromEnum(Unit.reverb)][0..n];
                            for (rv, bus) |*d, s| d.* += s * self.to_rev;
                        }
                    },
                    .reverb => self.plate.process(bus),
                    .chorus => self.chorus.process(bus),
                    .drive => self.drive.process(bus),
                }
                // THE RETURN STRIP: its EQ, then its fader, then the
                // duck, then into the mix. A silenced return rides the
                // fader's own ramp to zero — no click, and the tail
                // keeps running underneath it.
                if (self.ret_eq[i].on) self.ret_eq[i].processStereo(bus);
                const bit = @as(u32, 1) << i;
                const heard = (solo_mask == 0 or solo_mask & bit != 0) and
                    mute_mask & bit == 0;
                self.ret[i].apply(bus, if (heard) self.ret_tgt[i] else 0, self.rate);
                var out_peak: f32 = 0;
                const depth = self.duck_depth[i];
                var j: usize = 0;
                while (j + 1 < n) : (j += 2) {
                    var g: f32 = 1;
                    if (ducking and depth > 0)
                        g = @exp(-self.duck_scratch[j / 2] * depth * 0.11512925464970229);
                    const l = bus[j] * g;
                    const r = bus[j + 1] * g;
                    out[j] += l;
                    out[j + 1] += r;
                    out_peak = @max(out_peak, @max(@abs(l), @abs(r)));
                }
                pubMax(&self.ret_pub[i], out_peak);
            }
        }
    }
};

// ---------------------------------------------------------------- tests

const t = std.testing;

test "M33: the two dialects' bytes are free where they live, and the letters are not" {
    // IT: past Z ($1A), inside the & 0x1f window, and never the two
    // bytes the measurement took away ($1C OpenMPT's, $1D live there)
    for (IT_SEND_FX) |b| {
        try t.expect(b > 0x1A and b <= 0x1F);
        try t.expect(b != 0x1C and b != 0x1D);
    }
    // SD: the SW player's DEAD aliases ($17-$1B), never the escape
    for (SD_SEND_FX) |b| {
        try t.expect(b >= 0x18 and b <= 0x1B);
        try t.expect(b != 0x17);
    }
    // IT: a PAIR per byte; SD: ONE BYTE PER UNIT, typeable by hand
    // (s123) — `18 19 1A 1B` in order; and four distinct letters
    try t.expectEqual(IT_SEND_FX[0], IT_SEND_FX[1]);
    try t.expectEqual(IT_SEND_FX[2], IT_SEND_FX[3]);
    try t.expect(IT_SEND_FX[0] != IT_SEND_FX[2]);
    try t.expectEqual([N_UNITS]u8{ 0x18, 0x19, 0x1A, 0x1B }, SD_SEND_FX);
    for (0..N_UNITS) |i| {
        // the SD byte alone names the unit, whatever bit 7 says — a
        // hand-typed `19 40` is `b 40`, and no pair bit is written
        try t.expectEqual(@as(Unit, @enumFromInt(i)), sendUnitOf(.sd, SD_SEND_FX[i], 0).?);
        try t.expectEqual(@as(Unit, @enumFromInt(i)), sendUnitOf(.sd, SD_SEND_FX[i], 0x80).?);
        try t.expectEqual(@as(u8, 40), sendParam(.sd, @enumFromInt(i), 40));
    }
    try t.expectEqual(@as(u8, 0x80 | 40), sendParam(.it, .reverb, 40)); // IT's b keeps the bit
    for (0..N_UNITS) |i| {
        for (i + 1..N_UNITS) |j| try t.expect(SEND_LETTERS[i] != SEND_LETTERS[j]);
    }
    // the round trip both ways, per dialect, amount and all
    inline for (.{ Dialect.it, Dialect.sd }) |d| {
        inline for (.{ Unit.delay, Unit.reverb, Unit.chorus, Unit.drive }) |u| {
            const prm = sendParam(d, u, 40);
            try t.expectEqual(u, sendUnitOf(d, sendFxByte(d, u), prm).?);
            try t.expectEqual(@as(u8, 40), sendAmount(prm));
        }
        try t.expect(sendUnitOf(d, 0, 0) == null);
        try t.expect(sendUnitOf(d, 1, 0) == null); // $01 is A / SLIDE UP
        try t.expect(sendUnitOf(d, 0x1D, 0) == null); // ... and OpenMPT's
    }
    try t.expectEqual(@as(u8, SEND_MAX), sendAmount(0xFF)); // the rail
}

test "M33: the automation layer is an overlay, and clear hands the room back" {
    var a = Auto{};
    const room = [N_UNITS]u8{ 10, 20, 0, 0 };
    // nothing written: the console's own numbers, untouched
    try t.expectEqual(room, autoChan(&a, 3, room));
    try t.expectEqual(room, autoChip(&a, 1, room));

    a.setChan(3, .reverb, 55);
    try t.expectEqual([N_UNITS]u8{ 10, 55, 0, 0 }, autoChan(&a, 3, room));
    try t.expectEqual(room, autoChan(&a, 4, room)); // the neighbour is not moved
    a.setChip(1, .drive, 200); // over the rail: clamped where it lands
    try t.expectEqual(@as(u8, SEND_MAX), a.chip[1][3]);

    const before = a.gen.load(.acquire);
    a.clear();
    try t.expect(a.gen.load(.acquire) != before); // the engine must re-read
    try t.expect(!a.any);
    try t.expectEqual(room, autoChan(&a, 3, room));
    // and a null layer is M32 exactly
    try t.expectEqual(room, autoChan(null, 3, room));
}

fn rms(buf: []const f32) f32 {
    var acc: f64 = 0;
    for (buf) |s| acc += @as(f64, s) * s;
    return @floatCast(@sqrt(acc / @as(f64, @floatFromInt(@max(buf.len, 1)))));
}

fn heapRack() !*FxRack {
    const r = try t.allocator.create(FxRack);
    r.init();
    return r;
}

test "XXIX.B2: the rack built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig): different garbage under each, one built
    // through the pointer, one by the literal; `undefined` is skipped
    const a = try t.allocator.create(FxRack);
    defer t.allocator.destroy(a);
    const b = try t.allocator.create(FxRack);
    defer t.allocator.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    a.init();
    b.* = .{};
    try inplace.expectSame(FxRack, a, b);
    // ... and a unit's reset clears its lines without a constant: dirty
    // them, reset, and they are the default's zeroes again
    a.delay.buf[1][DELAY_CAP - 1] = 1;
    a.plate.line[3][7] = 1;
    a.plate.pre[9] = 1;
    a.plate.ap2.buf[5] = 1;
    a.chorus.line[2][11] = 1;
    a.reset();
    try inplace.expectSame(FxRack, a, b);
}

test "a virgin rack is silent and taps nothing" {
    var room: dsp.Room = .{};
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);
    try t.expect(!rack.begin(512));
    const tp = rack.taps(0, 512);
    try t.expect(!tp.any);
    var out: [1024]f32 = @splat(0.25);
    var ref: [1024]f32 = undefined;
    @memcpy(&ref, &out);
    rack.process(&out);
    try t.expectEqualSlices(f32, &ref, &out); // byte for byte
}

test "an oversized buffer is refused whole, never written past" {
    var room: dsp.Room = .{};
    room.fx.delay.on = true;
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);
    try t.expect(!rack.begin(FX_SPAN + 1));
    try t.expectEqual(@as(usize, 0), rack.span);
    try t.expect(!rack.taps(0, 16).any);
    // ... and the next honest one works again (a small build's span may
    // be under 256: the bound is FX_SPAN's, src/options.zig)
    try t.expect(rack.begin(@min(256, FX_SPAN)));
    try t.expect(rack.taps(0, @min(256, FX_SPAN)).any);
}

test "taps: a strip's send lands in its unit's bus and nowhere else" {
    var room: dsp.Room = .{};
    room.fx.delay.on = true;
    room.fx.chorus.on = true;
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);
    _ = rack.begin(64);
    const tp = rack.taps(0, 64);
    var strip: [128]f32 = @splat(1.0);
    var gains: [N_UNITS]f32 = @splat(0);
    gains[@intFromEnum(Unit.delay)] = 0.5;
    tp.addStrip(&strip, gains);
    try t.expectEqual(@as(f32, 0.5), rack.bus[@intFromEnum(Unit.delay)][0]);
    try t.expectEqual(@as(f32, 0), rack.bus[@intFromEnum(Unit.chorus)][0]);
    // a second strip ACCUMULATES (the bus is a sum)
    tp.addStrip(&strip, gains);
    try t.expectEqual(@as(f32, 1.0), rack.bus[@intFromEnum(Unit.delay)][0]);
    // ... and a reverb that is not live is not even a slice
    try t.expectEqual(@as(usize, 0), tp.bus[@intFromEnum(Unit.reverb)].len);
}

test "taps.sub: a nested span writes where its parent says" {
    var room: dsp.Room = .{};
    room.fx.reverb.on = true;
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);
    _ = rack.begin(64);
    const tp = rack.taps(16, 32); // frames 16..48 of the callback
    const inner = tp.sub(8, 4); // frames 24..28
    var strip: [8]f32 = @splat(2.0);
    var gains: [N_UNITS]f32 = @splat(0);
    gains[@intFromEnum(Unit.reverb)] = 1.0;
    inner.addStrip(&strip, gains);
    const bus = &rack.bus[@intFromEnum(Unit.reverb)];
    try t.expectEqual(@as(f32, 0), bus[23 * 2]);
    try t.expectEqual(@as(f32, 2.0), bus[24 * 2]);
    try t.expectEqual(@as(f32, 2.0), bus[27 * 2 + 1]);
    try t.expectEqual(@as(f32, 0), bus[28 * 2]);
}

test "delay: the echo lands one TIME later, at the dialed feedback" {
    var d = DelayUnit{};
    const k = Delay{ .on = true, .sync = false, .ms = 10, .mode = .mono, .fdbk = 50 };
    d.config(48000, &k, 0);
    try t.expectEqual(@as(usize, 480), d.len_l);
    var bus: [4800 * 2]f32 = @splat(0);
    bus[0] = 1.0; // one L impulse
    bus[1] = 1.0;
    d.process(&bus);
    // dry is GONE (100 % wet), the first repeat sits at exactly one
    // delay, the second one feedback down from it
    try t.expectEqual(@as(f32, 0), bus[0]);
    try t.expectApproxEqAbs(@as(f32, 1.0), bus[480 * 2], 0.001);
    try t.expectApproxEqAbs(@as(f32, 0.5), bus[960 * 2], 0.001);
    try t.expectApproxEqAbs(@as(f32, 0.25), bus[1440 * 2], 0.001);
}

test "delay: PING bounces left, right, left — and WIDTH is what parts them" {
    var d = DelayUnit{};
    var k = Delay{ .on = true, .sync = false, .ms = 10, .mode = .ping, .fdbk = 64, .width = 100 };
    d.config(48000, &k, 0);
    var bus: [4800 * 2]f32 = @splat(0);
    bus[0] = 1.0;
    bus[1] = 1.0;
    d.process(&bus);
    // repeat 1 is on the LEFT alone, repeat 2 on the RIGHT alone
    try t.expect(bus[480 * 2] > 0.5);
    try t.expectApproxEqAbs(@as(f32, 0), bus[480 * 2 + 1], 0.001);
    try t.expect(bus[960 * 2 + 1] > 0.3);
    try t.expectApproxEqAbs(@as(f32, 0), bus[960 * 2], 0.001);
    // ... and at WIDTH 0 the same bounce is dead centre
    k.width = 0;
    d.reset();
    d.config(48000, &k, 0);
    var bus2: [4800 * 2]f32 = @splat(0);
    bus2[0] = 1.0;
    bus2[1] = 1.0;
    d.process(&bus2);
    try t.expectApproxEqAbs(bus2[480 * 2], bus2[480 * 2 + 1], 0.0001);
}

test "delay: SYNC counts ROWS off the transport's own clock" {
    var d = DelayUnit{};
    const k = Delay{ .on = true, .sync = true, .rows2 = 6 }; // 3 rows
    // 125 BPM at speed 6 = 960 frames a tick, 5760 a row (48 kHz)
    const row: f32 = 48000.0 * 5.0 * 6.0 / (2.0 * 125.0);
    try t.expectEqual(@as(f32, 5760), row);
    d.config(48000, &k, row);
    try t.expectEqual(@as(usize, 17280), d.len_l);
    // twice the tempo, half the echo — no knob moved
    d.config(48000, &k, row / 2);
    try t.expectEqual(@as(usize, 8640), d.len_l);
    // ... and the ladder's longest stop still fits the line
    const long = Delay{ .on = true, .sync = true, .rows2 = 32 };
    d.config(48000, &long, row);
    try t.expect(d.len_l < DELAY_CAP - 2);
}

test "reverb: the tail decays, keeps ringing, and the sides differ" {
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    var p = &rack.plate;
    const k = Reverb{ .on = true, .decay = 40, .damp = 30 }; // RT60 ~1.2 s
    p.config(48000, &k);
    var bus: [48000 * 2]f32 = @splat(0); // one second
    bus[0] = 1.0;
    bus[1] = 1.0;
    p.process(&bus);
    // 0.1-0.2 s against 0.7-0.8 s: a tail, not a resonator
    const early = rms(bus[4800 * 2 .. 9600 * 2]);
    const late = rms(bus[33600 * 2 .. 38400 * 2]);
    try t.expect(early > 0.002); // it sounds
    try t.expect(late > 0.0); // and it is still sounding most of a second on
    try t.expect(late < early * 0.6); // ... decaying the whole way
    // a plate is not a mono delay: the two sides must disagree
    var diff: f32 = 0;
    var i: usize = 0;
    while (i + 1 < bus.len) : (i += 2) diff = @max(diff, @abs(bus[i] - bus[i + 1]));
    try t.expect(diff > 0.001);
    // and it is BOUNDED — a runaway tank is the one thing a reverb
    // may never do
    var quiet: [48000 * 2]f32 = @splat(0);
    p.process(&quiet);
    var tail: f32 = 0;
    for (quiet) |s| tail = @max(tail, @abs(s));
    try t.expect(tail < 1.0);
    try t.expect(!std.math.isNan(tail));
}

test "reverb: DECAY buys a longer tail" {
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    var p = &rack.plate;
    var last: f32 = 0;
    for ([_]u8{ 20, 60, 95 }) |dec| {
        p.reset();
        p.config(48000, &.{ .on = true, .decay = dec, .damp = 0 });
        var bus: [24000 * 2]f32 = @splat(0);
        bus[0] = 1.0;
        bus[1] = 1.0;
        p.process(&bus);
        const tail = rms(bus[12000 * 2 ..]); // the late half
        try t.expect(tail > last); // strictly longer, every stop
        last = tail;
    }
}

test "chorus: the wet moves, and the two sides are not the same wet" {
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    var c = &rack.chorus;
    c.config(48000, &.{ .on = true, .rate = 50, .depth = 60, .voices = 3, .spread = 100 });
    var bus: [9600 * 2]f32 = undefined;
    for (&bus, 0..) |*s, i| s.* = @sin(@as(f32, @floatFromInt(i / 2)) * 0.05);
    c.process(&bus);
    var l: f32 = 0;
    var r: f32 = 0;
    var diff: f32 = 0;
    var i: usize = 2000;
    while (i + 1 < bus.len) : (i += 2) {
        l = @max(l, @abs(bus[i]));
        r = @max(r, @abs(bus[i + 1]));
        diff = @max(diff, @abs(bus[i] - bus[i + 1]));
    }
    try t.expect(l > 0.1 and r > 0.1);
    try t.expect(diff > 0.05); // spread is real
}

test "drive: every shape stays inside the wall it promises" {
    for ([_]Shape{ .soft, .hard, .fold, .crush }) |sh| {
        var d = DriveUnit{};
        d.config(48000, &.{ .on = true, .shape = sh, .drive = 100, .bits = 4 });
        var bus: [512]f32 = undefined;
        for (&bus, 0..) |*s, i| s.* = @sin(@as(f32, @floatFromInt(i)) * 0.2) * 1.5;
        d.process(&bus);
        for (bus) |s| {
            try t.expect(!std.math.isNan(s));
            try t.expect(@abs(s) <= 1.01);
        }
    }
    // CRUSH really quantizes: 2 bits over a ramp can only land on the
    // steps the quantizer has
    var d = DriveUnit{};
    d.config(48000, &.{ .on = true, .shape = .crush, .drive = 0, .bits = 2, .tone = 0 });
    var bus: [256]f32 = undefined;
    for (&bus, 0..) |*s, i| s.* = @as(f32, @floatFromInt(i)) / 256.0;
    d.process(&bus);
    var seen: usize = 0;
    var prev: f32 = -9;
    for (bus) |s| {
        if (s != prev) seen += 1;
        prev = s;
    }
    try t.expect(seen <= 6); // a handful of steps, not 256 values
}

test "the rack: a live unit returns wet, and SOLO drops the dry" {
    var room: dsp.Room = .{};
    room.fx.delay = .{ .on = true, .sync = false, .ms = 10, .mode = .mono, .fdbk = 0 };
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);
    var strip: [2400 * 2]f32 = @splat(0);
    strip[0] = 1.0;
    strip[1] = 1.0;
    var g: [N_UNITS]f32 = @splat(0);
    g[0] = 1.0;
    var out: [2400 * 2]f32 = @splat(0);
    out[0] = 1.0; // the dry the strip also wrote into the bus
    out[1] = 1.0;
    _ = feed(rack, &strip, g, &out);
    try t.expectEqual(@as(f32, 1.0), out[0]); // dry untouched
    try t.expectApproxEqAbs(@as(f32, 1.0), out[480 * 2], 0.001); // the echo
    // SOLO: the dry goes, the wet stays — an audition, not a mute
    rack.solo.store(0b1111, .monotonic); // the group gesture = all four
    var out2: [2400 * 2]f32 = @splat(0);
    out2[0] = 1.0;
    out2[1] = 1.0;
    _ = feed(rack, &strip, g, &out2);
    try t.expectEqual(@as(f32, 0), out2[0]);
    try t.expect(out2[480 * 2] > 0.5);
}

test "the return strips: mute drops what comes back, the unit keeps running" {
    var room: dsp.Room = .{};
    // two units live off one strip, so the masks have something to pick
    room.fx.delay = .{ .on = true, .sync = false, .ms = 10, .mode = .mono, .fdbk = 0 };
    room.fx.drive = .{ .on = true, .shape = .soft, .drive = 0 };
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);

    // a STEADY strip and a steady dry, probed well past both the 10 ms
    // echo and the 1 ms declick ramp: every number below is a settled
    // one, so a missing return shows up as arithmetic
    var strip: [2400 * 2]f32 = @splat(0.5);
    var g: [N_UNITS]f32 = @splat(0);
    g[@intFromEnum(Unit.delay)] = 1.0;
    g[@intFromEnum(Unit.drive)] = 1.0;
    const DRY: f32 = 0.25;

    const Run = struct {
        fn probe(r: *FxRack, s: *[2400 * 2]f32, gains: [N_UNITS]f32) f32 {
            var out: [2400 * 2]f32 = @splat(DRY);
            _ = feed(r, s, gains, &out);
            return out[2000 * 2];
        }
    };

    const plain = Run.probe(rack, &strip, g); // dry + both returns
    try t.expect(plain > DRY + 0.5);

    // MUTE the delay's return: exactly its 0.5 leaves, the dry and the
    // other return stay where they were
    rack.mute.store(@as(u32, 1) << @intFromEnum(Unit.delay), .monotonic);
    const muted = Run.probe(rack, &strip, g);
    try t.expectApproxEqAbs(plain - 0.5, muted, 0.01);

    // SOLO one return: the dry goes AND the other return with it
    rack.mute.store(0, .monotonic);
    rack.solo.store(@as(u32, 1) << @intFromEnum(Unit.delay), .monotonic);
    const soloed = Run.probe(rack, &strip, g);
    try t.expectApproxEqAbs(@as(f32, 0.5), soloed, 0.01);

    // ... and a return that is BOTH soloed and muted stays muted (the
    // console's own composition — solo never overrides a mute)
    rack.mute.store(@as(u32, 1) << @intFromEnum(Unit.delay), .monotonic);
    try t.expect(@abs(Run.probe(rack, &strip, g)) < 0.01);

    // the glances OFF again is the mix it started as
    rack.mute.store(0, .monotonic);
    rack.solo.store(0, .monotonic);
    try t.expectApproxEqAbs(plain, Run.probe(rack, &strip, g), 0.01);
}

test "the return strips: the EQ shapes what comes back, ahead of the fader" {
    var room: dsp.Room = .{};
    room.fx.drive = .{ .on = true, .shape = .soft, .drive = 0 };
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);

    // a 12 kHz tone through the return: the HIGH shelf must move it
    var strip: [2400 * 2]f32 = undefined;
    for (0..2400) |i| {
        const s = @sin(@as(f32, @floatFromInt(i)) * std.math.pi * 0.5) * 0.5;
        strip[i * 2] = s;
        strip[i * 2 + 1] = s;
    }
    var g: [N_UNITS]f32 = @splat(0);
    g[@intFromEnum(Unit.drive)] = 1.0;

    const peak = struct {
        fn of(r: *FxRack, s: *[2400 * 2]f32, gains: [N_UNITS]f32) f32 {
            var out: [2400 * 2]f32 = @splat(0);
            _ = feed(r, s, gains, &out);
            var p: f32 = 0;
            for (out[1200 * 2 ..]) |v| p = @max(p, @abs(v));
            return p;
        }
    }.of;

    const flat = peak(rack, &strip, g);
    room.fx.drive.ret_eq = .{ .on = true, .hi_db = -12 };
    _ = gen.fetchAdd(1, .release);
    const cut = peak(rack, &strip, g);
    try t.expect(cut < flat * 0.5); // the shelf really took the top off

    room.fx.drive.ret_eq = .{ .on = true, .hi_db = 6 };
    _ = gen.fetchAdd(1, .release);
    try t.expect(peak(rack, &strip, g) > flat);

    // a BYPASSED EQ is the flat path, byte for byte
    room.fx.drive.ret_eq = .{ .on = false, .hi_db = 6 };
    _ = gen.fetchAdd(1, .release);
    try t.expectApproxEqAbs(flat, peak(rack, &strip, g), 0.0001);
}

/// One pass of `strip` through the rack into `out`, in spans of at most
/// `FX_SPAN` — the way `Engine.render` slices a long block (XXIX.B5: at
/// the default span every pass here is ONE span, as these tests always
/// drove it; at a small build's span it is many) — and the peak the
/// reverb's input bus held over the pass.
fn feed(rack: *FxRack, strip: []const f32, g: [N_UNITS]f32, out: []f32) f32 {
    var rev: f32 = 0;
    var off: usize = 0;
    while (off < out.len) {
        const n: usize = @min(out.len - off, FX_SPAN * 2);
        _ = rack.begin(n / 2);
        rack.taps(0, n / 2).addStrip(strip[off .. off + n], g);
        rack.process(out[off .. off + n]);
        for (rack.bus[@intFromEnum(Unit.reverb)][0..n]) |s| rev = @max(rev, @abs(s));
        off += n;
    }
    return rev;
}

test "the rack: DUCK 0 is exactly the return, and depth really bows it" {
    var room: dsp.Room = .{};
    room.fx.chorus = .{ .on = true, .depth = 0, .rate = 0, .voices = 2, .fdbk = 0 };
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);

    var strip: [4800 * 2]f32 = @splat(0.5);
    var g: [N_UNITS]f32 = @splat(0);
    g[@intFromEnum(Unit.chorus)] = 1.0;

    var dry: [4800 * 2]f32 = @splat(0.5); // a LOUD dry mix
    _ = feed(rack, &strip, g, &dry);
    var plain: f32 = 0;
    for (dry[4000 * 2 ..]) |s| plain = @max(plain, @abs(s));

    room.fx.chorus.duck = 100;
    _ = gen.fetchAdd(1, .release);
    rack.chorus.reset();
    var dry2: [4800 * 2]f32 = @splat(0.5);
    _ = feed(rack, &strip, g, &dry2);
    var ducked: f32 = 0;
    for (dry2[4000 * 2 ..]) |s| ducked = @max(ducked, @abs(s));
    try t.expect(ducked < plain); // the return bowed out of the way
}

test "the rack: the delay pours into the reverb only when asked" {
    var room: dsp.Room = .{};
    room.fx.delay = .{ .on = true, .sync = false, .ms = 5, .mode = .mono, .fdbk = 0 };
    room.fx.reverb = .{ .on = true, .decay = 50 };
    var gen = std.atomic.Value(u32).init(1);
    const rack = try heapRack();
    defer t.allocator.destroy(rack);
    rack.wire(&room, &gen, 48000);

    var strip: [4800 * 2]f32 = @splat(0);
    strip[0] = 1.0;
    strip[1] = 1.0;
    var g: [N_UNITS]f32 = @splat(0);
    g[@intFromEnum(Unit.delay)] = 1.0; // ONLY the delay is fed

    var out: [4800 * 2]f32 = @splat(0);
    const dry_rev = feed(rack, &strip, g, &out);

    room.fx.delay.to_rev = 100;
    _ = gen.fetchAdd(1, .release);
    rack.reset();
    rack.wire(&room, &gen, 48000);
    var out2: [4800 * 2]f32 = @splat(0);
    const wet_rev = feed(rack, &strip, g, &out2);
    try t.expect(wet_rev > dry_rev);
}

test "knobs: every unit knows it is virgin, and one nudge ends it" {
    var k = Knobs{};
    try t.expect(k.virgin());
    k.delay.fdbk = 41;
    try t.expect(!k.virgin());
    k.delay.fdbk = 40;
    try t.expect(k.virgin());
    // a dialed-but-bypassed unit is NOT virgin (the value must save,
    // the dsp.Room rule)
    k.reverb.decay = 80;
    try t.expect(!k.virgin());
}
