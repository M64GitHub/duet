//! DUST FM (block XXX): the audio-rate layer's PURE core — no reSID, no
//! allocation, no clock of its own.
//!
//! A software modulator writes a SID voice's frequency register once per
//! output sample: `base + base * depth * envelope * modulator`. reSID's
//! oscillator is a 24-bit accumulator that adds the 16-bit register on
//! every cycle (~20.5 cycles per sample at 48 kHz), so this is real,
//! phase-continuous frequency modulation, and the modulator costs no SID
//! voice. The register is UNSIGNED: there is no through-zero FM, so with a
//! symmetric modulator the clean FM index is at most 1 / ratio, and past
//! depth 100 % the FLOOR decides what the chip hears (and the note goes
//! sharp — the average frequency rises).
//!
//! Beside it, two more experiments on the same per-sample loop: THE C64
//! PROFILE (what a 6502 timer interrupt could do: 4 or 8 kHz updates,
//! 8-bit tables, the depth at 50 Hz, bad lines with the screen on) and
//! THE WAVE SEQUENCE (the waveform bits switched at audio rate, locked to
//! the oscillator's own phase).
//!
//! Phase 1 drives this from `duet --fm-render` (src/app/fmrender.zig)
//! through `fmlab.zig`; Phase 2 plugs it into dust.zig's Slot.
//!
//! DETERMINISM: the modulator is an integer phase over tables built at
//! comptime; per sample there is f64 `+ - * /` only (IEEE-exact on every
//! target), never a libm call. The one transcendental at run time is the
//! detune's `@exp2`, once per NOTE.

const std = @import("std");

/// PAL, the clock every DUET SID runs at (restated, like dust.zig does,
/// so this file stays free of engine.zig and its cImport).
pub const PAL_CLOCK: f64 = 985248.0;
/// SID frequency register units per Hz: 2^24 / clock.
pub const REG_PER_HZ: f64 = 16777216.0 / PAL_CLOCK;
pub const REG_MAX: f64 = 65535.0;

/// A PAL frame of the 6569 VIC-II: 312 lines of 63 cycles.
pub const FRAME_CYCLES: u64 = 312 * 63;

pub fn hzToReg(hz: f64) f64 {
    return hz * REG_PER_HZ;
}

/// IT's note numbering as DUET stores it: 1 = C-0, so 70 = A-5 = 440 Hz
/// (dust.sidFreq's anchor).
pub fn noteHz(note: u8) f64 {
    const semis: f64 = @as(f64, @floatFromInt(note)) - 70.0;
    return 440.0 * @exp2(semis / 12.0);
}

// ------------------------------------------------------------ the shapes

pub const ModWave = enum { sine, tri, saw, square, pulse };

/// What the register does where `base + deviation` leaves 0..65535.
pub const Floor = enum {
    /// stop at 0 (and at the top)
    clamp,
    /// |f|: the frequency folds back up at 0
    reflect,
    /// 16-bit wraparound, the 6502's own arithmetic: below 0 the
    /// register jumps to the top, above the top it lands low
    wrap,
};

const SINE_BITS = 12;
const SINE_LEN = 1 << SINE_BITS;

/// One turn of sine, Q15 (±32767 = ±1.0).
pub const SINE: [SINE_LEN]i16 = blk: {
    @setEvalBranchQuota(400_000);
    var tab: [SINE_LEN]i16 = undefined;
    for (0..SINE_LEN) |k| {
        const x = @as(f64, @floatFromInt(k)) * (2.0 * std.math.pi / @as(f64, SINE_LEN));
        tab[k] = @intFromFloat(@round(@sin(x) * 32767.0));
    }
    break :blk tab;
};

/// The modulator at `phase` (a full turn = 2^32), Q15: ±32767 is ±1.0.
/// Every shape is ZERO-MEAN and starts at 0 rising (sine's convention),
/// so a deviation never moves the average pitch while it stays above the
/// floor. `duty` (pulse only) is the high fraction in 1/65536: the high
/// level is 2(1-d), the low level -2d — at d = 1/2 that is the square,
/// and a narrow pulse spikes far up while dipping only a little: the
/// LOPSIDED modulator, which deviates upward past 100 % without ever
/// touching 0 (a pulse of duty d touches 0 at depth 1/(2d)).
pub fn modValue(wave: ModWave, phase: u32, duty: u32) i32 {
    return switch (wave) {
        .sine => SINE[phase >> (32 - SINE_BITS)],
        .saw => @as(i32, @intCast((phase +% 0x8000_0000) >> 16)) - 32768,
        .tri => blk: {
            const p: i32 = @intCast((phase +% 0x4000_0000) >> 15); // 0..131071
            break :blk if (p < 65536) p - 32768 else 98303 - p;
        },
        .square => if (phase < 0x8000_0000) 32767 else -32767,
        .pulse => blk: {
            const d: i64 = @min(@max(duty, 1), 65535);
            if ((phase >> 16) < d) {
                break :blk @intCast(@divTrunc(2 * (65536 - d) * 32767, 65536));
            }
            break :blk @intCast(-@divTrunc(2 * d * 32767, 65536));
        },
    };
}

/// The phase increment per output sample of a `hz` oscillator. Past the
/// output's Nyquist the modulator ALIASES (it is a sampled signal) — the
/// honest result, folded by the wrap, not hidden.
pub fn phaseInc(hz: f64, rate: f64) u32 {
    const x = hz / rate * 4294967296.0;
    if (!(x > 0)) return 0;
    return @intFromFloat(@mod(x, 4294967296.0));
}

/// The register value a frequency `f` (register units) becomes. FLOORED,
/// the way dust.sidFreq truncates: a depth-0 voice lands on exactly the
/// register DUST writes for the same note (440 Hz is 7492.504).
pub fn applyFloor(f: f64, floor: Floor) u16 {
    if (!std.math.isFinite(f)) return 0;
    switch (floor) {
        .clamp => {
            if (!(f > 0)) return 0;
            if (f >= REG_MAX) return 65535;
            return @intFromFloat(@floor(f));
        },
        .reflect => {
            const a = @abs(f);
            if (a >= REG_MAX) return 65535;
            return @intFromFloat(@floor(a));
        },
        .wrap => {
            // past ±4e18 the i64 itself would trap; nothing musical lives there
            const r: i64 = @intFromFloat(@floor(std.math.clamp(f, -4.0e18, 4.0e18)));
            return @truncate(@as(u64, @bitCast(r)));
        },
    }
}

// --------------------------------------------------------------- the lock

pub const LOCK_POINTS = 1024;
/// samples between two lock updates (1.5 kHz at 48 kHz: the depth
/// envelope moves smoothly, so the carrier's correction steps unheard)
pub const LOCK_EVERY = 32;

/// THE PITCH LOCK's divisor: the AVERAGE of `1 + d * modulator` once the
/// floor has had it. Past the depth where the modulator reaches 0 Hz the
/// floor raises the average frequency — the clamp stalls, the reflection
/// folds up — so the note goes sharp, and worse: at a whole-number ratio
/// the carrier then runs MORE than its share of cycles per modulator
/// cycle, the two precess, and the spectrum leaves the harmonics (s173,
/// measured: at 250 % more energy between the note's harmonics than on
/// them — heard as a warble that sweeps as the depth falls). Dividing the
/// carrier by this keeps the average on the note and the ratio harmonic.
///
/// Counted as 1 + the floor's EXCESS over the unclipped signal (whose
/// mean is exactly 1), over the modulator's own table: EXACTLY 1.0 where
/// nothing clips, so a lock never moves a sample below 100 %, and no libm.
/// The wrap has no average worth keeping: 1.
pub fn floorMean(wave: ModWave, duty: u32, d: f64, floor: Floor) f64 {
    if (floor == .wrap or !(d > 0)) return 1.0;
    var excess: f64 = 0;
    for (0..LOCK_POINTS) |k| {
        const ph: u32 = @as(u32, @intCast(k)) << (32 - 10);
        const x = 1.0 + d * (@as(f64, @floatFromInt(modValue(wave, ph, duty))) / 32768.0);
        if (x < 0) excess -= x;
    }
    if (excess == 0) return 1.0;
    const k: f64 = if (floor == .reflect) 2.0 else 1.0;
    return 1.0 + k * excess / @as(f64, LOCK_POINTS);
}

// ------------------------------------------------------- the depth envelope

/// The depth's own envelope, 0..1 of the patch's depth. The attack is a
/// LINEAR ramp from 0 (so a long attack is a clean depth sweep); decay
/// and release are exponential, each `ms` the time to cover 95 % of the
/// way (three time constants) — an FM pluck decays the way a struck
/// thing does. One-pole steps, plain arithmetic: no libm per sample.
pub const DepthEnv = struct {
    attack: f64 = 0, // samples
    k_decay: f64 = 1, // per-sample one-pole coefficient
    sustain: f64 = 1,
    k_release: f64 = 1,
    stage: Stage = .idle,
    level: f64 = 0,

    pub const Stage = enum { idle, attack, decay, sustain, release };

    pub fn set(self: *DepthEnv, attack_ms: f64, decay_ms: f64, sustain: f64, release_ms: f64, rate: f64) void {
        self.attack = @max(attack_ms, 0) * rate / 1000.0;
        self.k_decay = coef(decay_ms, rate);
        self.sustain = std.math.clamp(sustain, 0, 1);
        self.k_release = coef(release_ms, rate);
    }

    fn coef(ms: f64, rate: f64) f64 {
        const tau = @max(ms, 0) * rate / 1000.0 / 3.0;
        if (tau <= 1.0) return 1.0;
        return 1.0 / tau;
    }

    /// Key sync: every note's depth starts from 0.
    pub fn gateOn(self: *DepthEnv) void {
        self.level = 0;
        self.stage = .attack;
    }

    pub fn gateOff(self: *DepthEnv) void {
        if (self.stage != .idle) self.stage = .release;
    }

    /// Advance one sample; the level for the sample about to render.
    pub fn step(self: *DepthEnv) f64 {
        switch (self.stage) {
            .idle, .sustain => {},
            .attack => {
                if (self.attack < 1.0) {
                    self.level = 1;
                } else {
                    self.level += 1.0 / self.attack;
                }
                if (self.level >= 1.0 - 1e-9) {
                    self.level = 1;
                    self.stage = .decay;
                }
            },
            .decay => {
                self.level += (self.sustain - self.level) * self.k_decay;
                if (@abs(self.level - self.sustain) < 1e-7) {
                    self.level = self.sustain;
                    self.stage = .sustain;
                }
            },
            .release => {
                self.level -= self.level * self.k_release;
                if (self.level < 1e-7) {
                    self.level = 0;
                    self.stage = .idle;
                }
            },
        }
        return self.level;
    }
};

// --------------------------------------------------------- the C64 profile

/// What a 6502 timer interrupt could do. The CIA counts `period` cycles
/// (123 = 8010 Hz, 246 = 4005 Hz); each underflow's handler adds one
/// 8x8 product — a 256-entry signed 8-bit table at the top byte of a
/// 16-bit (8.8) phase, times an 8-bit depth — to the base and writes the
/// register. The depth (and with it the depth envelope) is recomputed at
/// 50 Hz, as a frame player would. With the screen ON, an underflow that
/// lands in a bad line's stolen window (cycles 12..54 of every eighth
/// line, 25 per frame) is serviced when the CPU gets the bus back.
/// Delays below one output sample (~20 cycles) cannot be heard as such:
/// a write lands on the sample grid either way.
pub const C64 = struct {
    period: u32 = 123,
    screen: bool = false,

    next_irq: u64 = 0,
    next_frame: u64 = 0,
    phase: u16 = 0,
    inc: u16 = 0,
    d8: u8 = 0,
    base: u16 = 0,
    out: u16 = 0,
    pending_depth: bool = false,

    /// The frame player starts a note at cycle `now`: the base, the
    /// modulator's step and phase, and the depth AT ONCE (the next
    /// `at`). The CIA timer and the frame keep their own grids — the
    /// interrupts before `now` belonged to the note before.
    pub fn noteOn(self: *C64, base: f64, mod_hz: f64, now: u64) void {
        self.base = applyFloor(base, .clamp);
        self.out = self.base;
        const x = mod_hz * @as(f64, @floatFromInt(self.period)) / PAL_CLOCK * 65536.0;
        self.inc = if (x > 0) @intFromFloat(@mod(@round(x), 65536.0)) else 0;
        self.phase = 0;
        if (self.next_irq < now) {
            const p: u64 = self.period;
            self.next_irq += (now - self.next_irq + p - 1) / p * p;
        }
        if (self.next_frame < now) {
            self.next_frame += (now - self.next_frame + FRAME_CYCLES - 1) / FRAME_CYCLES * FRAME_CYCLES;
        }
        self.pending_depth = true;
    }

    fn frame(self: *C64, base: f64, d: f64) void {
        self.base = applyFloor(base, .clamp);
        const x = @round(base * d / 127.0);
        self.d8 = if (!(x > 0)) 0 else if (x >= 255) 255 else @intFromFloat(x);
    }

    /// The register value for the sample that starts at cycle `now`:
    /// every frame and every interrupt due by then has run. `base` and
    /// `d` are what the frame player would compute at a frame: the
    /// carrier (the pitch lock's, when on) and the depth as a fraction of
    /// it; the frame turns them into the 16-bit base and the 8-bit depth.
    pub fn at(self: *C64, now: u64, wave: ModWave, duty: u32, floor: Floor, base: f64, d: f64) u16 {
        if (self.pending_depth) {
            self.frame(base, d);
            self.pending_depth = false;
        }
        while (true) {
            const irq_at = self.next_irq + (if (self.screen) badLineDelay(self.next_irq) else 0);
            // the frame player first when both are due: it is the main
            // loop's work at the frame, the interrupt only reads its result
            if (self.next_frame <= now and self.next_frame <= irq_at) {
                self.frame(base, d);
                self.next_frame += FRAME_CYCLES;
                continue;
            }
            if (irq_at > now) break;
            const idx: u32 = self.phase >> 8;
            const v8 = @divFloor(modValue(wave, idx << 24, duty), 256);
            const f: i32 = @as(i32, self.base) + v8 * @as(i32, self.d8);
            self.out = applyFloor(@floatFromInt(f), floor);
            self.phase +%= self.inc;
            self.next_irq += self.period;
        }
        return self.out;
    }
};

/// How long an interrupt at `cyc` waits for the bus (PAL, YSCROLL 3, the
/// power-on default; no sprites): the VIC owns cycles 15..54 of a bad
/// line and BA drops at 12, so the CPU gets it back at 55.
pub fn badLineDelay(cyc: u64) u64 {
    const pos = cyc % FRAME_CYCLES;
    const line = pos / 63;
    const x = pos % 63;
    if (line < 0x30 or line > 0xF7) return 0;
    if (line & 7 != 3) return 0;
    if (x < 12 or x > 54) return 0;
    return 55 - x;
}

// --------------------------------------------------------- the operator

pub const Params = struct {
    /// modulator = note x ratio (0.5, 3.5, ... allowed)
    ratio: f64 = 1,
    /// the modulator's detune in cents
    detune_cents: f64 = 0,
    /// > 0: a fixed modulator in Hz, the ratio ignored
    mod_hz: f64 = 0,
    /// the carrier ratio: the SID runs at note x carrier
    carrier: f64 = 1,
    /// peak deviation as a fraction of the carrier (1.0 = 100 %)
    depth: f64 = 0,
    wave: ModWave = .sine,
    /// pulse duty, 1/65536
    duty: u32 = 32768,
    floor: Floor = .clamp,
    /// THE PITCH LOCK (see floorMean): past 100 % the carrier is divided
    /// by the floor's average, so the note stays on pitch and a whole-
    /// number ratio stays harmonic. Off = the raw floor, sharp and drifting.
    lock: bool = true,
};

/// One FM voice: the modulator, its depth envelope, and (optionally) the
/// C64 profile in place of the per-sample road.
pub const Op = struct {
    p: Params = .{},
    env: DepthEnv = .{},
    rate: f64 = 48000,
    c64: ?C64 = null,

    /// the carrier, register units, unrounded
    base: f64 = 0,
    phase: u32 = 0,
    inc: u32 = 0,
    lock_div: f64 = 1,
    lock_n: u32 = 0,

    /// A note starts at PAL cycle `now` (only the C64 profile reads it).
    pub fn noteOn(self: *Op, note_hz: f64, now: u64) void {
        self.base = hzToReg(note_hz * self.p.carrier);
        const fm_hz = self.modHz(note_hz);
        self.inc = phaseInc(fm_hz, self.rate);
        self.phase = 0;
        self.lock_n = 0;
        self.lock_div = 1;
        self.env.gateOn();
        if (self.c64) |*c| c.noteOn(self.base, fm_hz, now);
    }

    pub fn modHz(self: *const Op, note_hz: f64) f64 {
        if (self.p.mod_hz > 0) return self.p.mod_hz;
        return note_hz * self.p.ratio * @exp2(self.p.detune_cents / 1200.0);
    }

    pub fn noteOff(self: *Op) void {
        self.env.gateOff();
    }

    /// The register value the chip runs at for the next output sample,
    /// which starts at PAL cycle `now` (only the C64 profile reads it).
    pub fn next(self: *Op, now: u64) u16 {
        const lvl = self.env.step();
        const d = self.p.depth * lvl;
        if (self.p.lock) {
            if (self.lock_n == 0) self.lock_div = floorMean(self.p.wave, self.p.duty, d, self.p.floor);
            self.lock_n = (self.lock_n + 1) % LOCK_EVERY;
        }
        const base = if (self.lock_div == 1.0) self.base else self.base / self.lock_div;
        if (self.c64) |*c| {
            return c.at(now, self.p.wave, self.p.duty, self.p.floor, base, d);
        }
        const m = modValue(self.p.wave, self.phase, self.p.duty);
        self.phase +%= self.inc;
        const dev = base * d * (@as(f64, @floatFromInt(m)) / 32768.0);
        return applyFloor(base + dev, self.p.floor);
    }
};

// ------------------------------------------------------- the wave sequence

pub const SEQ_MAX = 8;

/// The control register's waveform bits, switched at audio rate. The
/// position is read from the CARRIER'S OWN PHASE, mirrored here from the
/// register values written and the cycles each sample runs (the note
/// starts with the test bit, so the chip's accumulator and this mirror
/// both start at 0) — so a pitch-tracked sequence is a stable new
/// single-cycle shape, and under FM it follows the modulated phase. Free
/// mode runs `hz` steps a second on its own clock instead.
pub const WaveSeq = struct {
    /// waveform bits as they sit in the control register ($10 tri, $20
    /// saw, $40 pulse, $80 noise, combinations, 0 = no waveform)
    steps: [SEQ_MAX]u8 = @splat(0x20),
    len: u8 = 0,
    /// steps per carrier cycle (pitch-tracked)
    per_cycle: f64 = 1,
    /// > 0: free-running steps per second
    hz: f64 = 0,

    acc: u64 = 0,
    t: u64 = 0,

    pub fn noteOn(self: *WaveSeq) void {
        self.acc = 0;
        self.t = 0;
    }

    /// The waveform bits for the sample about to render.
    pub fn wave(self: *const WaveSeq, rate: f64) u8 {
        if (self.len == 0) return self.steps[0];
        const pos: f64 = if (self.hz > 0)
            @as(f64, @floatFromInt(self.t)) / rate * self.hz
        else
            @as(f64, @floatFromInt(self.acc)) / 16777216.0 * self.per_cycle;
        const i: u64 = @intFromFloat(@floor(@max(pos, 0)));
        return self.steps[@intCast(i % self.len)];
    }

    /// That sample ran `cycles` cycles at register value `reg`.
    pub fn advance(self: *WaveSeq, reg: u16, cycles: u64) void {
        self.acc += @as(u64, reg) * cycles;
        self.t += 1;
    }
};

// ---------------------------------------------------------------- THE GRAPH

// s173, m64's "full FM madness with SID flavour in the path": up to four
// software operators and the SID in ONE modulation matrix. The rule the
// chip sets, and the whole design:
//
//   * a connection INTO the SID (`sid`) goes through its frequency
//     register — frequency modulation, bounded by 0 Hz: the floor and the
//     pitch lock apply, the amount is % of the carrier;
//   * every other connection is PHASE modulation in software, unbounded
//     (through zero is fine), the amount an FM index in radians: into an
//     operator (`opN`), or into `bend` — the SID's OUTPUT, phase-modulated
//     AFTER the chip through a modulated delay, the index counted at the
//     note's fundamental (harmonic k sees k times it);
//   * the SID's audio is a SOURCE like any operator (±1 at a full-level
//     voice), one sample late wherever it closes a loop.
//
// A self-connection is FEEDBACK (the average of the last two outputs, the
// DX way of keeping it stable). Operators run op4 -> op1: a higher operator
// reaches a lower one in the same sample, anything else one sample late.

pub const MAX_OPS = 4;
/// 16: enough for every connection four operators and the chip can
/// usefully make, and small enough that DUST's three voices of state stay
/// under the in-place rule's 4 KB (dustrack.FmSlot asserts it)
pub const MAX_CONNS = 16;
/// the smallest bend ring (`bendLen` sizes the real one from the lowest note)
pub const BEND_LEN = 8192;
/// a full-level SID voice after the DC blocker peaks near this (one
/// voice, volume 15): the SID's audio is divided by it to be a ±1 source,
/// and a software operator heard at gain 1 is this loud
pub const SID_FULL: f64 = 0.25;
/// the longest pitch-lock window, in seconds (a modulator slower than
/// 1 Hz into the SID is averaged over 1 s, not its period)
pub const LOCK_MAX_S: f64 = 1.0;

pub const Node = enum(u3) {
    op1,
    op2,
    op3,
    op4,
    sid,
    bend,

    pub fn isOp(n: Node) bool {
        return @intFromEnum(n) < MAX_OPS;
    }
};

pub const OpSpec = struct {
    wave: ModWave = .sine,
    duty: u32 = 32768,
    /// frequency = note x ratio ...
    ratio: f64 = 1,
    /// ... unless a fixed Hz is given
    hz: f64 = 0,
    detune_cents: f64 = 0,
    /// attack ms, decay ms, sustain 0..1, release ms (DepthEnv's shape)
    env: [4]f64 = .{ 0, 0, 1, 300 },
};

pub const Conn = struct { from: Node, to: Node, amount: f64 };

pub const Graph = struct {
    ops: [MAX_OPS]OpSpec = @splat(.{}),
    conns: [MAX_CONNS]Conn = undefined,
    n: usize = 0,
    /// what is heard: op1..op4, then the SID (after the bend). A software
    /// operator at 1 is as loud as a full SID voice
    out: [MAX_OPS + 1]f64 = .{ 0, 0, 0, 0, 1 },
    floor: Floor = .clamp,
    lock: bool = true,
    /// XXX Phase 3 — THE SID'S OWN TARGETS (m64, s174: one SID row, one
    /// source each). An audio-rate offset on the voice's PULSE WIDTH
    /// register (12-bit units) and on the chip's filter CUTOFF (11-bit
    /// units), each from ONE source — an operator, or the SID's own sound
    /// one sample late; and a HARD SYNC from one operator's cycle (its
    /// phase wrapping restarts the SID voice). Null is none.
    pw_src: ?Node = null,
    pw_amt: f64 = 0,
    cut_src: ?Node = null,
    cut_amt: f64 = 0,
    sync_src: ?usize = null,

    /// Does the pulse width / the cutoff take an offset at all?
    pub fn pwOn(self: *const Graph) bool {
        return self.pw_src != null and self.pw_amt != 0;
    }
    pub fn cutOn(self: *const Graph) bool {
        return self.cut_src != null and self.cut_amt != 0;
    }

    pub fn connect(self: *Graph, from: Node, to: Node, amount: f64) error{ TooMany, NotASource }!void {
        if (from == .bend) return error.NotASource;
        if (self.n >= MAX_CONNS) return error.TooMany;
        self.conns[self.n] = .{ .from = from, .to = to, .amount = amount };
        self.n += 1;
    }

    /// --compare's A pass: every connection off, the same things heard
    pub fn unmodulated(self: Graph) Graph {
        var g = self;
        g.n = 0;
        return g;
    }

    /// an operator that is heard, takes part in a connection, or feeds one
    /// of the SID's own targets
    pub fn opUsed(self: *const Graph, i: usize) bool {
        if (self.out[i] != 0) return true;
        if (self.pwOn() and self.pw_src.? == @as(Node, @enumFromInt(i))) return true;
        if (self.cutOn() and self.cut_src.? == @as(Node, @enumFromInt(i))) return true;
        if (self.sync_src) |k| if (k == i) return true;
        for (self.conns[0..self.n]) |c| {
            if (@intFromEnum(c.from) == i or @intFromEnum(c.to) == i) return true;
        }
        return false;
    }
};

// ------------------------------------------------------- THE SIX ALGORITHMS
//
// m64 kept all six positions (s173, "keep all 6"): they are DUST's named
// algorithms. Each is a fixed topology of up to four connections whose
// AMOUNTS the patch dials; every operator also has its own feedback and
// every source its own level in the mix, in all six.

pub const Edge = struct { from: Node, to: Node };

pub const Algo = struct {
    name: []const u8,
    /// what it is, in one line (the face's hint)
    hint: []const u8,
    edges: [4]?Edge,
    /// the amounts a fresh pick starts from, per edge
    amt: [4]f32,
    /// the mix a fresh pick starts from: op1..op4, then the SID
    out: [MAX_OPS + 1]f32,
};

fn link(from: Node, to: Node) ?Edge {
    return .{ .from = from, .to = to };
}

pub const ALGOS = [6]Algo{
    .{ .name = "SID LAST", .hint = "operators stacked into the SID's register; the SID is heard",
       .edges = .{ link(.op3, .op2), link(.op2, .op1), link(.op1, .sid), null }, .amt = .{ 0, 1.5, 100, 0 },
       .out = .{ 0, 0, 0, 0, 1 } },
    .{ .name = "SID FIRST", .hint = "the SID's sound modulates a digital carrier, op1, which is heard",
       .edges = .{ link(.sid, .op1), link(.op2, .op1), null, null }, .amt = .{ 2.5, 0, 0, 0 },
       .out = .{ 1, 0, 0, 0, 0 } },
    .{ .name = "SID MIDDLE", .hint = "op2 into the SID's register, the SID's sound into op1",
       .edges = .{ link(.op2, .sid), link(.sid, .op1), link(.op3, .op2), null }, .amt = .{ 80, 2.5, 0, 0 },
       .out = .{ 1, 0, 0, 0, 0.4 } },
    .{ .name = "BEND", .hint = "the SID's own sound bent after the chip, by op1 (and op3)",
       .edges = .{ link(.op2, .op1), link(.op1, .bend), link(.op3, .bend), null }, .amt = .{ 0, 3, 0, 0 },
       .out = .{ 0, 0, 0, 0, 1 } },
    .{ .name = "FEEDBACK", .hint = "the SID's sound fed back into its own register, and through op1",
       .edges = .{ link(.sid, .sid), link(.sid, .op1), link(.op1, .sid), null }, .amt = .{ 60, 0, 0, 0 },
       .out = .{ 0, 0, 0, 0, 1 } },
    .{ .name = "DIGITAL", .hint = "two carriers heard: op1 (struck by op2) and the SID (by op3)",
       .edges = .{ link(.op2, .op1), link(.op3, .sid), link(.op4, .op3), null }, .amt = .{ 2.5, 80, 0, 0 },
       .out = .{ 0.7, 0, 0, 0, 0.7 } },
};

/// One algorithm with its amounts, feedback and mix as a Graph. An edge at
/// 0 and a feedback at 0 make no connection at all.
pub fn graphFrom(
    algo: usize,
    ops: [MAX_OPS]OpSpec,
    amt: [4]f32,
    fb: [MAX_OPS]f32,
    out: [MAX_OPS + 1]f32,
    floor: Floor,
    lock: bool,
) Graph {
    var g: Graph = .{ .ops = ops, .floor = floor, .lock = lock };
    for (0..MAX_OPS + 1) |i| g.out[i] = out[i];
    const a = ALGOS[@min(algo, ALGOS.len - 1)];
    for (a.edges, 0..) |edge, k| {
        if (edge) |ed| if (amt[k] != 0) g.connect(ed.from, ed.to, amt[k]) catch {};
    }
    for (0..MAX_OPS) |i| {
        if (fb[i] != 0) g.connect(@enumFromInt(i), @enumFromInt(i), fb[i]) catch {};
    }
    return g;
}

/// The same graph without its bend: a SID has one output, so in a chord
/// only one voice's operators bend it.
pub fn withoutBend(g: Graph) Graph {
    var o = g;
    o.n = 0;
    for (g.conns[0..g.n]) |c| {
        if (c.to != .bend) o.connect(c.from, c.to, c.amount) catch {};
    }
    return o;
}

/// The lowest frequency any source into the SID's register runs at, for a
/// note of `note_hz` (an operator's own; the SID's own when it feeds itself).
fn slowestIntoSid(g: *const Graph, note_hz: f64, carrier: f64) f64 {
    var f: f64 = std.math.inf(f64);
    for (g.conns[0..g.n]) |c| {
        if (c.to != .sid) continue;
        const hz = if (c.from == .sid) note_hz * carrier else opHz(g.ops[@intFromEnum(c.from)], note_hz);
        if (hz > 0) f = @min(f, hz);
    }
    return f;
}

fn opHz(o: OpSpec, note_hz: f64) f64 {
    return if (o.hz > 0) o.hz else note_hz * o.ratio * @exp2(o.detune_cents / 1200.0);
}

/// THE PITCH LOCK's window for the graph (s173, the bass fix): one period
/// of the slowest source into the SID — a boxcar that long averages that
/// source (and every harmonic of it) EXACTLY, where a 20 ms smoother rippled
/// at bass rates and the ripple itself was heard as extra FM. Samples.
pub fn lockLen(g: *const Graph, rate: f64, note_hz: f64, carrier: f64) usize {
    const f = slowestIntoSid(g, note_hz, carrier);
    if (!std.math.isFinite(f)) return 1;
    const n = @min(@round(rate / f), LOCK_MAX_S * rate);
    return @max(@as(usize, @intFromFloat(n)), 1);
}

/// The bend's ring for notes down to `low_hz`: twice the deepest swing the
/// bend's sources can ask for at that note, plus room for the Hermite read
/// (s173, the bass fix: a fixed 8192 clamped deep bends below ~C-2).
pub fn bendLen(g: *const Graph, rate: f64, low_hz: f64) usize {
    var sum: f64 = 0;
    for (g.conns[0..g.n]) |c| {
        if (c.to == .bend) sum += @abs(c.amount);
    }
    const t0 = sum * 2.0 / (2.0 * std.math.pi * @max(low_hz, 1.0)) * rate + 8.0;
    const need: usize = @intFromFloat(@ceil(2.0 * t0 + 8.0));
    return @max(need, BEND_LEN);
}

/// A phase offset in turns as a u32 phase step (negative and large wrap).
pub fn turnsToPhase(turns: f64) u32 {
    if (!std.math.isFinite(turns)) return 0;
    const x = @mod(std.math.clamp(turns, -1.0e9, 1.0e9) * 4294967296.0, 4294967296.0);
    return @truncate(@as(u64, @intFromFloat(x)));
}

/// 4-point Hermite between y1 and y2 at x in [0, 1): exactly y1 at x = 0.
fn hermite(y0: f64, y1: f64, y2: f64, y3: f64, x: f64) f64 {
    const c1 = 0.5 * (y2 - y0);
    const c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3;
    const c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2);
    return ((c3 * x + c2) * x + c1) * x + y1;
}

/// One voice of the graph. Per output sample: `ops()`, then `sidReg()` for
/// the register the chip runs this sample at, then the chip renders, then
/// `mix(dry)` with that sample (DC-blocked, the chip's own scale) returns
/// what is heard. Its two buffers are the caller's — the bend's ring
/// (`bendLen`) and the lock's window (`lockLen`, the longest note's) — so
/// this struct stays small.
pub const Bufs = struct { bend: []f64, lock: []f64 };

pub const GraphVoice = struct {
    g: Graph,
    rate: f64,
    ring: []f64,
    lbuf: []f64,
    env: [MAX_OPS]DepthEnv = @splat(.{}),
    used: [MAX_OPS]bool = @splat(false),
    phase: [MAX_OPS]u32 = @splat(0),
    inc: [MAX_OPS]u32 = @splat(0),
    y: [MAX_OPS]f64 = @splat(0),
    y1: [MAX_OPS]f64 = @splat(0),
    y2: [MAX_OPS]f64 = @splat(0),
    /// the SID's audio last sample, ±1 at a full-level voice
    sid1: f64 = 0,
    base: f64 = 0,
    note_hz: f64 = 1,
    lock_ex: f64 = 0,
    lock_len: usize = 1,
    lock_i: usize = 0,
    lock_sum: f64 = 0,
    lock_nz: usize = 0,
    bending: bool = false,
    tau0: f64 = 0,
    w: usize = 0,
    /// Phase 3: the sync source's cycle wrapped this sample
    sync_now: bool = false,

    pub fn init(g: Graph, rate: f64, bufs: Bufs) GraphVoice {
        var v: GraphVoice = .{ .g = g, .rate = rate, .ring = bufs.bend, .lbuf = bufs.lock };
        for (0..MAX_OPS) |i| {
            const en = g.ops[i].env;
            v.env[i].set(en[0], en[1], en[2], en[3], rate);
            v.used[i] = g.opUsed(i);
        }
        for (g.conns[0..g.n]) |c| {
            if (c.to == .bend and c.amount != 0) v.bending = v.ring.len > 0;
        }
        @memset(v.ring, 0);
        return v;
    }

    pub fn noteOn(self: *GraphVoice, note_hz: f64, carrier: f64) void {
        self.note_hz = @max(note_hz, 1e-3);
        self.base = hzToReg(note_hz * carrier);
        for (0..MAX_OPS) |i| {
            self.inc[i] = phaseInc(opHz(self.g.ops[i], note_hz), self.rate);
            self.phase[i] = 0;
            self.y[i] = 0;
            self.y1[i] = 0;
            self.y2[i] = 0;
            self.env[i].gateOn();
        }
        self.sync_now = false;
        self.sid1 = 0;
        self.lock_ex = 0;
        self.lock_len = @min(lockLen(&self.g, self.rate, note_hz, carrier), @max(self.lbuf.len, 1));
        self.lock_i = 0;
        self.lock_sum = 0;
        self.lock_nz = 0;
        if (self.lbuf.len > 0) @memset(self.lbuf[0..self.lock_len], 0);
        if (self.bending) {
            // the read head's centre: far enough back that the deepest
            // swing (sources bounded by ~2: a lopsided pulse, a resonant
            // SID) never reads the future
            var sum: f64 = 0;
            for (self.g.conns[0..self.g.n]) |c| {
                if (c.to == .bend) sum += @abs(c.amount);
            }
            const t0 = sum * 2.0 / (2.0 * std.math.pi * self.note_hz) * self.rate + 2.0;
            self.tau0 = @min(t0, @as(f64, @floatFromInt(self.ring.len / 2)));
        }
    }

    pub fn noteOff(self: *GraphVoice) void {
        for (&self.env) |*en| en.gateOff();
    }

    fn incsFor(self: *GraphVoice, note_hz: f64) void {
        for (0..MAX_OPS) |i| self.inc[i] = phaseInc(opHz(self.g.ops[i], note_hz), self.rate);
    }

    /// The note moved under a sounding voice (a glide, a pitch table, a
    /// vibrato): the carrier and every ratio follow, no phase restarts.
    pub fn setPitch(self: *GraphVoice, note_hz: f64, carrier: f64) void {
        self.note_hz = @max(note_hz, 1e-3);
        self.base = hzToReg(note_hz * carrier);
        self.incsFor(self.note_hz);
    }

    /// A new graph under a sounding voice (an edit while it plays): the
    /// numbers change, the phases, envelopes and history do not.
    pub fn retune(self: *GraphVoice, g: Graph) void {
        self.g = g;
        self.bending = false;
        for (g.conns[0..g.n]) |c| {
            if (c.to == .bend and c.amount != 0) self.bending = self.ring.len > 0;
        }
        for (0..MAX_OPS) |i| {
            const en = g.ops[i].env;
            self.env[i].set(en[0], en[1], en[2], en[3], self.rate);
            self.used[i] = g.opUsed(i);
        }
        self.incsFor(self.note_hz);
    }

    fn src(self: *const GraphVoice, n: Node, for_op: ?usize, sid_now: f64) f64 {
        if (n == .sid) return if (for_op != null) self.sid1 else sid_now;
        const j: usize = @intFromEnum(n);
        if (for_op) |i| {
            if (j == i) return 0.5 * (self.y1[j] + self.y2[j]); // feedback
            if (j < i) return self.y1[j]; // not run yet this sample
        }
        return self.y[j];
    }

    /// The software operators for this sample, op4 first.
    pub fn ops(self: *GraphVoice) void {
        var k: usize = MAX_OPS;
        while (k > 0) {
            k -= 1;
            if (!self.used[k]) continue;
            var off: f64 = 0;
            for (self.g.conns[0..self.g.n]) |c| {
                if (@intFromEnum(c.to) == k) off += c.amount * self.src(c.from, k, 0);
            }
            const lvl = self.env[k].step();
            const o = self.g.ops[k];
            const m = modValue(o.wave, self.phase[k] +% turnsToPhase(off / (2.0 * std.math.pi)), o.duty);
            self.y[k] = lvl * (@as(f64, @floatFromInt(m)) / 32768.0);
            const before = self.phase[k];
            self.phase[k] +%= self.inc[k];
            // Phase 3: THE SYNC is the operator's own cycle, unmodulated —
            // its accumulator wrapping is a new period of the master
            if (self.g.sync_src) |si| {
                if (si == k and self.phase[k] < before) self.sync_now = true;
            }
        }
    }

    /// Phase 3 — the offset on the pulse width register this sample, in its
    /// 12-bit units (0 when nothing feeds it). Call after `ops()`.
    pub fn pwOff(self: *const GraphVoice) f64 {
        if (!self.g.pwOn()) return 0;
        return self.g.pw_amt * self.src(self.g.pw_src.?, null, self.sid1);
    }

    /// ... and on the filter cutoff, in its 11-bit units.
    pub fn cutOff(self: *const GraphVoice) f64 {
        if (!self.g.cutOn()) return 0;
        return self.g.cut_amt * self.src(self.g.cut_src.?, null, self.sid1);
    }

    /// Did the sync source start a new cycle this sample? Asking clears it.
    pub fn takeSync(self: *GraphVoice) bool {
        const s = self.sync_now;
        self.sync_now = false;
        return s;
    }

    /// The frequency register for this sample: the carrier, plus every
    /// connection into `sid` as % of it, through the floor (and the lock).
    pub fn sidReg(self: *GraphVoice) u16 {
        var x: f64 = 0;
        var any = false;
        for (self.g.conns[0..self.g.n]) |c| {
            if (c.to != .sid) continue;
            x += (c.amount / 100.0) * (if (c.from == .sid) self.sid1 else self.src(c.from, null, 0));
            any = true;
        }
        if (!any) return applyFloor(self.base, .clamp);
        if (self.g.lock and self.g.floor != .wrap and self.lbuf.len > 0) {
            // the floor's excess over the unclipped signal, averaged over
            // one period of the slowest source: exactly 0 while nothing
            // clips (the count of non-zero entries says so, not the sum)
            const v = 1.0 + x;
            const k: f64 = if (self.g.floor == .reflect) 2.0 else 1.0;
            const ex = if (v < 0) -v * k else 0;
            const old = self.lbuf[self.lock_i];
            self.lbuf[self.lock_i] = ex;
            if (old != 0) self.lock_nz -= 1;
            if (ex != 0) self.lock_nz += 1;
            self.lock_sum += ex - old;
            if (self.lock_nz == 0) self.lock_sum = 0;
            self.lock_i += 1;
            if (self.lock_i >= self.lock_len) self.lock_i = 0;
            self.lock_ex = @max(self.lock_sum, 0) / @as(f64, @floatFromInt(self.lock_len));
        }
        const b = if (self.lock_ex == 0) self.base else self.base / (1.0 + self.lock_ex);
        return applyFloor(b * (1.0 + x), self.g.floor);
    }

    /// The chip rendered `dry` (DC-blocked, its own scale): bend it, mix,
    /// and remember it as a source for the next sample.
    pub fn mix(self: *GraphVoice, dry: f64) f64 {
        return self.mixScaled(dry, 1.0);
    }

    /// `mix` in the caller's scale: `scale` is what a full-scale chip
    /// sample (1.0 = 32768) is in `dry`'s units (DUST's rack works after
    /// its own gain), so the SID's audio is still ±1 at a full voice and a
    /// heard operator is still as loud as one.
    pub fn mixScaled(self: *GraphVoice, dry: f64, scale: f64) f64 {
        const heard_sid = self.bendSid(dry, scale);
        const o: f64 = if (self.g.out[MAX_OPS] != 0) self.g.out[MAX_OPS] * heard_sid else 0;
        const all = self.addOps(o, scale);
        self.endSample(dry, scale);
        return all;
    }

    /// `acc` plus the heard operators, in the caller's scale (added one
    /// by one onto `acc`, the order the lab's pins were taken in).
    pub fn addOps(self: *const GraphVoice, acc: f64, scale: f64) f64 {
        var o = acc;
        for (0..MAX_OPS) |i| {
            if (self.g.out[i] != 0) o += self.g.out[i] * self.y[i] * SID_FULL * scale;
        }
        return o;
    }

    /// The sample is over: the SID's audio becomes next sample's source.
    pub fn endSample(self: *GraphVoice, dry: f64, scale: f64) void {
        self.sid1 = if (scale != 0) dry / (SID_FULL * scale) else 0;
        self.y2 = self.y1;
        self.y1 = self.y;
    }

    /// The SID's output through the bend (as it is when nothing bends).
    pub fn bendSid(self: *GraphVoice, dry: f64, scale: f64) f64 {
        const sid_now = if (scale != 0) dry / (SID_FULL * scale) else 0;
        var heard_sid = dry;
        if (self.bending) {
            const L = self.ring.len;
            self.ring[self.w] = dry;
            var off: f64 = 0;
            for (self.g.conns[0..self.g.n]) |c| {
                if (c.to == .bend) off += c.amount * self.src(c.from, null, sid_now);
            }
            const dev = off / (2.0 * std.math.pi * self.note_hz) * self.rate;
            const tau = std.math.clamp(self.tau0 + dev, 2.0, @as(f64, @floatFromInt(L - 4)));
            const pos = @as(f64, @floatFromInt(self.w)) - tau + @as(f64, @floatFromInt(L));
            const fi = @floor(pos);
            const frac = pos - fi;
            const i: usize = @as(usize, @intFromFloat(fi)) % L;
            heard_sid = hermite(
                self.ring[(i + L - 1) % L],
                self.ring[i],
                self.ring[(i + 1) % L],
                self.ring[(i + 2) % L],
                frac,
            );
            self.w = (self.w + 1) % L;
        }
        return heard_sid;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "fm: every modulator shape is zero-mean and starts at 0 rising" {
    for ([_]ModWave{ .sine, .tri, .saw, .square, .pulse }) |w| {
        var sum: i64 = 0;
        const n: u32 = 1 << 16;
        var k: u32 = 0;
        while (k < n) : (k += 1) sum += modValue(w, k << 16, 32768);
        // a mean within 1/2 LSB of Q15 per sample
        try t.expect(@abs(@divTrunc(sum, @as(i64, n))) <= 1);
    }
    try t.expectEqual(@as(i32, 0), modValue(.sine, 0, 0));
    try t.expectEqual(@as(i32, 0), modValue(.tri, 0, 0));
    try t.expectEqual(@as(i32, 0), modValue(.saw, 0, 0));
    try t.expect(modValue(.sine, 1 << 28, 0) > 0);
    try t.expect(modValue(.tri, 1 << 28, 0) > 0);
    try t.expect(modValue(.saw, 1 << 28, 0) > 0);
}

test "fm: the lopsided pulse — duty 10 % dips to -0.2 and spikes to +1.8" {
    const d: u32 = 6554; // 10 %
    const hi = modValue(.pulse, 0, d);
    const lo = modValue(.pulse, 0x8000_0000, d);
    try t.expect(@abs(hi - 58981) <= 2);
    try t.expect(@abs(lo + 6553) <= 2);
    // the square IS the pulse at half duty
    try t.expectEqual(modValue(.square, 0, 0), modValue(.pulse, 0, 32768));
    try t.expectEqual(modValue(.square, 0x8000_0000, 0), modValue(.pulse, 0x8000_0000, 32768));
}

test "fm: the floor — clamp stops, reflect folds, wrap wraps like a 6502" {
    try t.expectEqual(@as(u16, 0), applyFloor(-100, .clamp));
    try t.expectEqual(@as(u16, 100), applyFloor(-100, .reflect));
    try t.expectEqual(@as(u16, 65436), applyFloor(-100, .wrap));
    try t.expectEqual(@as(u16, 65535), applyFloor(70000, .clamp));
    try t.expectEqual(@as(u16, 65535), applyFloor(70000, .reflect));
    try t.expectEqual(@as(u16, 70000 - 65536), applyFloor(70000, .wrap));
    try t.expectEqual(@as(u16, 7492), applyFloor(7492.4, .clamp));
    try t.expectEqual(@as(u16, 0), applyFloor(std.math.nan(f64), .wrap));
}

test "fm: depth 0 writes the carrier's register every sample, unmoved" {
    var op: Op = .{ .p = .{ .ratio = 3.5, .depth = 0 } };
    op.env.set(0, 300, 0.2, 500, 48000);
    op.noteOn(440.0, 0);
    const want = applyFloor(hzToReg(440.0), .clamp);
    try t.expectEqual(@as(u16, 7492), want); // dust.sidFreq(70, 0)'s value
    for (0..10_000) |n| try t.expectEqual(want, op.next(n * 20));
}

test "fm: at depth 100 % a sine modulator spans 0 .. 2x the carrier" {
    var op: Op = .{ .p = .{ .ratio = 1, .depth = 1.0 } };
    op.noteOn(440.0, 0);
    var lo: u16 = 65535;
    var hi: u16 = 0;
    for (0..48_000) |n| {
        const r = op.next(n * 20);
        lo = @min(lo, r);
        hi = @max(hi, r);
    }
    try t.expect(lo <= 2);
    try t.expect(@abs(@as(i32, hi) - 2 * 7492) <= 2);
}

test "fm: the pitch lock — exactly 1 where nothing clips, the floor's average past it" {
    // sine at 100 % touches 0 but never goes below: no excess
    try t.expectEqual(@as(f64, 1.0), floorMean(.sine, 32768, 1.0, .clamp));
    try t.expectEqual(@as(f64, 1.0), floorMean(.saw, 32768, 0.5, .reflect));
    try t.expectEqual(@as(f64, 1.0), floorMean(.sine, 32768, 9.0, .wrap));
    // the clamped sine's average, (pi + 2 asin(1/d) + 2 sqrt(d^2 - 1)) / 2 pi
    const d: f64 = 2.5;
    const a = std.math.asin(1.0 / d);
    const want = (std.math.pi + 2.0 * a + 2.0 * @sqrt(d * d - 1.0)) / (2.0 * std.math.pi);
    try t.expectApproxEqAbs(want, floorMean(.sine, 32768, d, .clamp), 1e-3); // 1.360
    // the reflection folds the excess back up: twice the clamp's
    try t.expectApproxEqAbs(2.0 * want - 1.0, floorMean(.sine, 32768, d, .reflect), 2e-3);
    // a saw is uniform: (d + 1)^2 / 4d
    try t.expectApproxEqAbs((d + 1) * (d + 1) / (4 * d), floorMean(.saw, 32768, d, .clamp), 2e-3);
}

test "fm: locked, the register's average stays on the note at 250 %" {
    for ([_]bool{ true, false }) |lock| {
        var op: Op = .{ .p = .{ .ratio = 1, .depth = 2.5, .lock = lock } };
        op.noteOn(440.0, 0);
        var sum: f64 = 0;
        const n: usize = 48_000 * 2; // 2 s, a whole number of 440 Hz cycles
        for (0..n) |k| sum += @floatFromInt(op.next(k * 20));
        const ratio = sum / @as(f64, @floatFromInt(n)) / hzToReg(440.0);
        if (lock) {
            try t.expect(@abs(ratio - 1.0) < 0.002);
        } else {
            try t.expect(ratio > 1.3); // the raw clamp: ~36 % sharp
        }
    }
}

test "fm: the depth envelope — linear attack, 95 % decay in its time, release to 0" {
    var e: DepthEnv = .{};
    e.set(10, 100, 0.25, 50, 1000); // 1 kHz: 10 samples, 100, 50
    e.gateOn();
    var lvl: f64 = 0;
    for (0..10) |_| lvl = e.step();
    try t.expectApproxEqAbs(@as(f64, 1.0), lvl, 1e-9);
    for (0..100) |_| lvl = e.step();
    // 95 % of the way from 1 to 0.25 after the decay time
    try t.expect(@abs(lvl - (0.25 + 0.75 * 0.05)) < 0.01);
    e.gateOff();
    for (0..50) |_| lvl = e.step();
    try t.expect(lvl < 0.25 * 0.06);
}

test "fm: the C64 profile — interrupts on the CIA period, the depth at 50 Hz, 8-bit steps" {
    var c: C64 = .{ .period = 123 };
    c.noteOn(7492, 440, 0);
    // no interrupt has fired before cycle 0's frame: the frame player sets
    // d8 first, then the first interrupt writes base + sin(0) * d8 = base
    try t.expectEqual(@as(u16, 7492), c.at(0, .sine, 32768, .clamp, 7492, 1.0));
    try t.expectEqual(@as(u8, 59), c.d8); // 7492 / 127, rounded
    // between two interrupts the register holds
    const r1 = c.at(124, .sine, 32768, .clamp, 7492, 1.0);
    try t.expectEqual(r1, c.at(200, .sine, 32768, .clamp, 7492, 1.0));
    // a later depth reaches d8 only at the next frame
    _ = c.at(FRAME_CYCLES - 1, .sine, 32768, .clamp, 7492, 0);
    try t.expectEqual(@as(u8, 59), c.d8);
    _ = c.at(FRAME_CYCLES, .sine, 32768, .clamp, 7492, 0);
    try t.expectEqual(@as(u8, 0), c.d8);
}

test "fm: bad lines — 25 per PAL frame, the CPU back at cycle 55" {
    var lines: u32 = 0;
    var line: u64 = 0;
    while (line < 312) : (line += 1) {
        if (badLineDelay(line * 63 + 30) > 0) lines += 1;
    }
    try t.expectEqual(@as(u32, 25), lines);
    try t.expectEqual(@as(u64, 25), badLineDelay(51 * 63 + 30)); // line $33
    try t.expectEqual(@as(u64, 0), badLineDelay(51 * 63 + 55));
    try t.expectEqual(@as(u64, 0), badLineDelay(52 * 63 + 30));
}

test "fm: the wave sequence follows the carrier's mirrored phase" {
    var s: WaveSeq = .{ .len = 2, .per_cycle = 2 };
    s.steps[0] = 0x20;
    s.steps[1] = 0x40;
    s.noteOn();
    // a register of 2^14 runs a quarter turn in 256 cycles
    try t.expectEqual(@as(u8, 0x20), s.wave(48000));
    s.advance(16384, 256); // 1/4 turn -> position 0.5
    try t.expectEqual(@as(u8, 0x20), s.wave(48000));
    s.advance(16384, 256); // 1/2 turn -> position 1.0: the second step
    try t.expectEqual(@as(u8, 0x40), s.wave(48000));
    s.advance(16384, 512); // a full turn -> position 2: the first again
    try t.expectEqual(@as(u8, 0x20), s.wave(48000));
}

test "fm graph: nothing connected, the SID alone, is the plain register and the dry chip" {
    var lk: [48000]f64 = undefined;
    var ring: [64]f64 = undefined;
    var v = GraphVoice.init(.{}, 48000, .{ .bend = &ring, .lock = &lk });
    v.noteOn(440.0, 1);
    for (0..100) |k| {
        v.ops();
        try t.expectEqual(@as(u16, 7492), v.sidReg());
        const dry: f64 = if (k % 3 == 0) -0.0 else @as(f64, @floatFromInt(k)) * 1e-3;
        const o = v.mix(dry);
        try t.expectEqual(@as(u64, @bitCast(dry)), @as(u64, @bitCast(o)));
    }
}

test "fm graph: a heard operator alone is its waveform at the note, as loud as a full SID voice" {
    var lk: [48000]f64 = undefined;
    var ring: [64]f64 = undefined;
    var g: Graph = .{};
    g.out = .{ 1, 0, 0, 0, 0 };
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    v.noteOn(375.0, 1); // 128 samples a cycle
    var peak: f64 = 0;
    var crossings: usize = 0;
    var last: f64 = 0;
    for (0..48000) |_| {
        v.ops();
        _ = v.sidReg();
        const o = v.mix(0);
        peak = @max(peak, @abs(o));
        if (last < 0 and o >= 0) crossings += 1;
        last = o;
    }
    try t.expect(@abs(peak - SID_FULL) < 1e-3);
    try t.expect(crossings >= 374 and crossings <= 376);
}

test "fm graph: feedback 0 is no feedback, and feedback bends the sine" {
    var lk: [48000]f64 = undefined;
    var ring: [64]f64 = undefined;
    var a: Graph = .{};
    a.out = .{ 1, 0, 0, 0, 0 };
    var b = a;
    try b.connect(.op1, .op1, 0);
    var c = a;
    try c.connect(.op1, .op1, 1.5);
    var va = GraphVoice.init(a, 48000, .{ .bend = &ring, .lock = &lk });
    var ring_b: [64]f64 = undefined;
    var vb = GraphVoice.init(b, 48000, .{ .bend = &ring_b, .lock = &lk });
    var ring_c: [64]f64 = undefined;
    var vc = GraphVoice.init(c, 48000, .{ .bend = &ring_c, .lock = &lk });
    va.noteOn(220, 1);
    vb.noteOn(220, 1);
    vc.noteOn(220, 1);
    var diff: f64 = 0;
    for (0..4800) |_| {
        va.ops();
        vb.ops();
        vc.ops();
        const x = va.mix(0);
        const y = vb.mix(0);
        const z = vc.mix(0);
        try t.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(y)));
        diff += @abs(x - z);
    }
    try t.expect(diff > 10);
}

test "fm graph: into the SID is % of the carrier, and the lock keeps the average on the note" {
    var lk: [48000]f64 = undefined;
    var ring: [64]f64 = undefined;
    var g: Graph = .{};
    try g.connect(.op1, .sid, 250);
    g.ops[0].ratio = 1;
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    v.noteOn(440.0, 1);
    var sum: f64 = 0;
    var lo: u16 = 65535;
    const n: usize = 48000 * 2;
    for (0..n) |_| {
        v.ops();
        const r = v.sidReg();
        sum += @floatFromInt(r);
        lo = @min(lo, r);
        _ = v.mix(0);
    }
    try t.expectEqual(@as(u16, 0), lo); // 250 % reaches the floor
    try t.expect(@abs(sum / @as(f64, @floatFromInt(n)) / hzToReg(440.0) - 1.0) < 0.01);
}

test "fm graph: a bend of 0 is no bend; a bend moves the SID's own sound" {
    var lk: [48000]f64 = undefined;
    var ring: [BEND_LEN]f64 = undefined;
    var g: Graph = .{};
    try g.connect(.op1, .bend, 0);
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    try t.expect(!v.bending);
    var g2: Graph = .{};
    try g2.connect(.op1, .bend, 3);
    var ring2: [BEND_LEN]f64 = undefined;
    var w = GraphVoice.init(g2, 48000, .{ .bend = &ring2, .lock = &lk });
    try t.expect(w.bending);
    v.noteOn(220, 1);
    w.noteOn(220, 1);
    var diff: f64 = 0;
    for (0..9600) |k| {
        // a 1 kHz sine standing in for the chip
        const dry = 0.2 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(k)) / 48000.0);
        v.ops();
        w.ops();
        _ = v.sidReg();
        _ = w.sidReg();
        try t.expectEqual(dry, v.mix(dry));
        diff += @abs(w.mix(dry) - dry);
    }
    try t.expect(diff > 100);
}

test "fm graph: the bass lock — one period of a 32.7 Hz modulator, no ripple, the average on the note" {
    var ring: [64]f64 = undefined;
    var lk: [48000]f64 = undefined;
    var g: Graph = .{};
    try g.connect(.op1, .sid, 250);
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    const hz: f64 = 32.703; // C-2
    v.noteOn(hz, 1);
    try t.expectEqual(lockLen(&g, 48000, hz, 1), v.lock_len);
    try t.expectEqual(@as(usize, 1468), v.lock_len);
    // past the first window the divisor holds still within a period
    var lo: f64 = 1e9;
    var hi: f64 = 0;
    var sum: f64 = 0;
    const n: usize = 1468 * 40;
    for (0..n) |k| {
        v.ops();
        const r = v.sidReg();
        _ = v.mix(0);
        if (k >= 1468 * 4) {
            lo = @min(lo, v.lock_ex);
            hi = @max(hi, v.lock_ex);
            sum += @floatFromInt(r);
        }
    }
    try t.expect(hi - lo < 0.003 * (1.0 + hi)); // the old 20 ms smoother: ~25 %
    const avg = sum / @as(f64, @floatFromInt(n - 1468 * 4));
    try t.expect(@abs(avg / hzToReg(hz) - 1.0) < 0.01);
}

test "fm graph: the bend's ring fits a deep bend on the lowest note" {
    var g: Graph = .{};
    try g.connect(.op1, .bend, 8);
    const len = bendLen(&g, 48000, 16.35); // C-1
    // the read head's centre (noteOn's tau0) sits inside half the ring
    const t0 = 8.0 * 2.0 / (2.0 * std.math.pi * 16.35) * 48000.0 + 2.0;
    try t.expect(@as(f64, @floatFromInt(len)) / 2.0 > t0);
    try t.expectEqual(@as(usize, BEND_LEN), bendLen(&Graph{}, 48000, 16.35));
    try t.expectEqual(@as(usize, 1), lockLen(&Graph{}, 48000, 16.35, 1));
}

test "fm graph: the six algorithms build their own edges, a 0 amount connects nothing" {
    var ops: [MAX_OPS]OpSpec = @splat(.{});
    ops[1].ratio = 2;
    for (ALGOS, 0..) |a, i| {
        const g = graphFrom(i, ops, a.amt, @splat(0), a.out, .clamp, true);
        var want: usize = 0;
        for (a.edges, 0..) |ed, k| {
            if (ed != null and a.amt[k] != 0) want += 1;
        }
        try t.expectEqual(want, g.n);
        try t.expectEqual(a.out[MAX_OPS], g.out[MAX_OPS]);
    }
    // feedback is a self-connection; the bend leaves with withoutBend
    const g = graphFrom(3, ops, .{ 1, 3, 2, 0 }, .{ 0.5, 0, 0, 0 }, ALGOS[3].out, .clamp, true);
    try t.expectEqual(@as(usize, 4), g.n);
    try t.expectEqual(@as(usize, 2), withoutBend(g).n);
}

test "fm graph: retune keeps a sounding voice's phase, setPitch moves the ratios" {
    var ring: [64]f64 = undefined;
    var lk: [4800]f64 = undefined;
    var g: Graph = .{};
    g.out = .{ 1, 0, 0, 0, 0 };
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    v.noteOn(220, 1);
    for (0..100) |_| {
        v.ops();
        _ = v.mix(0);
    }
    const ph = v.phase[0];
    var g2 = g;
    g2.ops[0].ratio = 2;
    v.retune(g2);
    try t.expectEqual(ph, v.phase[0]);
    try t.expectEqual(phaseInc(440, 48000), v.inc[0]);
    v.setPitch(110, 1);
    try t.expectEqual(phaseInc(220, 48000), v.inc[0]);
    try t.expectEqual(ph, v.phase[0]);
}

test "fm graph: Phase 3 — the SID IN targets, and a sync on the operator's own cycle" {
    var lk: [4800]f64 = undefined;
    var ring: [64]f64 = undefined;
    // nothing set: no offset, no sync, and no operator woken for them
    var g: Graph = .{};
    g.out = .{ 0, 0, 0, 0, 1 };
    try std.testing.expect(!g.pwOn() and !g.cutOn());
    try std.testing.expect(!g.opUsed(1));
    // PW from op2, CUT from op2 too, SYNC from op3: both are in use now
    g.pw_src = .op2;
    g.pw_amt = 1000;
    g.cut_src = .op2;
    g.cut_amt = -400;
    g.sync_src = 2;
    try std.testing.expect(g.opUsed(1) and g.opUsed(2));
    g.ops[2].ratio = 1; // the master at the note: 375 Hz = 128 samples a cycle
    var v = GraphVoice.init(g, 48000, .{ .bend = &ring, .lock = &lk });
    v.noteOn(375.0, 2.5);
    var syncs: usize = 0;
    var pw_peak: f64 = 0;
    for (0..4800) |_| {
        v.ops();
        // the offsets are the source this sample times the amount
        try std.testing.expectApproxEqAbs(1000 * v.y[1], v.pwOff(), 1e-9);
        try std.testing.expectApproxEqAbs(-400 * v.y[1], v.cutOff(), 1e-9);
        pw_peak = @max(pw_peak, @abs(v.pwOff()));
        if (v.takeSync()) syncs += 1;
        try std.testing.expect(!v.takeSync()); // asking clears it
        _ = v.sidReg();
        _ = v.mix(0);
    }
    // 4800 samples of a 128-sample cycle: 37 wraps (the 38th is at 4864)
    try std.testing.expectEqual(@as(usize, 37), syncs);
    try std.testing.expect(pw_peak > 900); // a sine at full level swings the whole amount
    // an amount of 0 is no target, whatever the source
    g.pw_amt = 0;
    try std.testing.expect(!g.pwOn());
}
