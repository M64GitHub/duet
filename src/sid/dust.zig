//! DUST — the DUET-native SID synth (block XIII). THE PURE CORE.
//!
//! `docs/DESIGN-DUST.md` is the authority; this file is §4 made real.
//! What DUST is, in one paragraph: a DUET-mode instrument that owns ONE
//! FULL reSID INSTANCE — three voices, one filter — and drives it from
//! software at rates no C64 player routine can reach. Every C64 player
//! is a slave to the raster IRQ; DUST cuts the wire, and the tables that
//! land in XIII.b each get their own clock in Hz.
//!
//! THIS IS XIII.a — THE SLOT AND THE HOME. The engine here is the
//! embryo the letter asks for: a patch of STATIC REGISTERS, note-on /
//! note-off / cut, and the write funnel every later letter emits
//! through. The four tables, the resolver, the topologies and the
//! dialect arrive in b–e; each of them adds fields to `Patch` and
//! control-tick work to `Slot`, and neither shape changes.
//!
//! PURE ZIG — no cImport, so `zig build test` stays reSID-free and the
//! whole thing is unit-testable from the player root, exactly like
//! `swvoice`/`swplayer`/`swhybrid`. The reSID side (one instance per
//! armed slot, the strip, the DC blocker) is `dustrack.zig`.
//!
//! THREAD RULES, verbatim from the house:
//!   - every register write lands at a render-span boundary, so it is
//!     sample-accurate. `Slot` never renders; it only emits.
//!   - the patch bank is read LIVE (a pointer, never a copy — THE STALE
//!     JAM, s44). Every field is fixed-size, so no patch edit will ever
//!     need a device stop.
//!   - the UI thread never calls a `Slot` method that writes. It pushes
//!     into the lock-free ring (`pushNoteOn`/`pushNoteOff`/`pushAllOff`)
//!     and the audio thread drains it at a span head.

const std = @import("std");
const rig = @import("rig.zig"); // Model + MAX_DUST/DUST_BASE (pure too)

/// Slots, patches, and how long a table is once XIII.b gives it one.
pub const MAX_SLOTS: usize = rig.MAX_DUST;
pub const PATCHES: usize = 32;
pub const TABLE_LEN: usize = 64;
pub const NAME_LEN: usize = 24;

/// The patch's TYPE + VERSION dispatch key (§4.2). v1 is DUST itself;
/// a patch whose engine byte we do not know is left alone and never
/// played, which is how a future engine travels through an old build
/// without being silently misread.
pub const ENGINE_DUST_V1: u8 = 1;

/// PAL, the clock every DUET SID runs at (engine.PAL_CLOCK, restated so
/// this module stays dependency-free — `dust_clock_matches_engine` in
/// the player test root pins the two together).
pub const PAL_CLOCK: f64 = 985248.0;

// ------------------------------------------------------------ the patch

pub const VoiceMode = enum(u2) { unison, grain, chord };
pub const GateSource = enum(u1) { wave_table, grain };
pub const HardRestart = enum(u2) { off, soft, full };

/// The filter as the patch seeds it at note-on (§4.2 `filter_base`).
/// XIII.b's filter TABLE writes over the held value from here; the
/// per-field `set_*` flags of a table step have no meaning on a base,
/// which is why this is its own struct and not a `FilterStep`.
pub const FilterBase = struct {
    /// $D415/$D416 — 11 bits, 0..2047.
    cutoff: u16 = 1024,
    /// $D417 high nibble.
    resonance: u4 = 0,
    /// Which of the three voices go through the filter ($D417 bits 0-2).
    route: u3 = 0,
    /// $D418 bits 4-6.
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
};

/// One patch. XIII.a's fields only — every later letter appends, and
/// the `.zon` block reads absent fields as the default, so a patch
/// written by any build opens in any other.
pub const Patch = struct {
    engine: u8 = ENGINE_DUST_V1,
    name: [NAME_LEN]u8 = @splat(0),
    /// PER PATCH (§5.2): a 6581 patch is a 6581 sound. Applied at
    /// note-on — reSID's `set_chip_model` swaps static table pointers
    /// and allocates nothing (vendor/resid/sid.cc:58).
    model: rig.Model = .mos6581,
    /// The control clock, Hz — 250..4000, the rate the scan engine will
    /// run at from XIII.b. Stored now so the patch is self-contained.
    control_hz: u16 = 1000,
    voice_mode: VoiceMode = .unison,
    hard_restart: HardRestart = .off,
    gate_source: GateSource = .wave_table,
    /// Per voice: the $D404 control byte's WAVEFORM half. Bit 0 (GATE)
    /// is never the patch's — §4.3's held gate composites it in.
    wave: [3]u8 = @splat(0x20),
    /// Per voice: $D402/$D403, 12 bits (0..4095; 2048 = a square).
    pw: [3]u16 = @splat(2048),
    /// Per voice: the AD ($D405) and SR ($D406) register pair, packed
    /// AD<<8|SR — one u16 per voice, the design's `adsr: [3]u16`.
    adsr: [3]u16 = @splat(0x08C8),
    voice_enable: [3]bool = @splat(true),
    /// Per voice, cents. THE FAT: three saws a few cents apart is the
    /// thing a raster-locked player cannot hold steady.
    detune_cents: [3]i8 = .{ 0, -9, 9 },
    filter: FilterBase = .{},
    /// $D418's low nibble — the chip's master volume.
    volume: u4 = 15,

    /// The name without its zero padding.
    pub fn nameTrim(self: *const Patch) []const u8 {
        var n: usize = 0;
        while (n < self.name.len and self.name[n] != 0) n += 1;
        return self.name[0..n];
    }

    pub fn setName(self: *Patch, s: []const u8) void {
        self.name = @splat(0);
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
    }

    /// THE SLOT LAW (M27) asks one question of every slot: is it empty?
    /// A DUST patch is empty when nobody has moved a knob on it — and a
    /// blank D## IS the default patch (the saw-solo precedent, IV.3), so
    /// "empty" and "the default" are the same state on purpose. It is
    /// what the `.zon` omits and what the rack draws dim.
    pub fn isBlank(self: *const Patch) bool {
        return std.meta.eql(self.*, defaultPatch());
    }
};

/// THE DEFAULT PATCH — what a blank D## plays, and the sound XIII.a
/// exists to produce. Three sawtooth voices nine cents apart: a chorus
/// no C64 ever held, because holding it needs sub-cent frequency
/// arithmetic per voice and a player that is not counting raster lines.
/// The filter is OFF (route 0) deliberately — the 6581's filter is dark
/// and part-dependent, and a fresh slot must MAKE A SOUND, never a
/// mystery.
pub fn defaultPatch() Patch {
    var p = Patch{};
    // name it after what it is; the rack shows this until you rename it
    const n = "THREE SAWS";
    @memcpy(p.name[0..n.len], n);
    return p;
}

// ------------------------------------------------------- the write funnel

/// WHO WROTE THAT REGISTER (§4.5). Every write carries its source, so
/// `--dust-trace` can answer "which step did that" instead of
/// "something changed". XIII.a has four; the letters add their own.
pub const Src = enum(u8) {
    note_on,
    note_off,
    /// the patch's own static registers, written at note-on
    patch,
    /// the chip-wide registers ($D415-$D418)
    common,
    /// a full silence (arm, park, transport stop, reset)
    reset,
};

pub const WriteFn = *const fn (ctx: *anyopaque, reg: u8, val: u8, src: Src) void;

fn nullWrite(ctx: *anyopaque, reg: u8, val: u8, src: Src) void {
    _ = ctx;
    _ = reg;
    _ = val;
    _ = src;
}
var null_ctx: u8 = 0;

// ------------------------------------------------------------ note maths

/// IT internal note (1..120) + a cent offset -> the SID's 16-bit
/// frequency register. IT note 70 is A-5 = 440 Hz (swhybrid's own
/// anchor), and the SID's register is `f * 2^24 / clock`.
///
/// ONE CONVERSION, ONCE (§4.3): the caller sums note, detune, table and
/// modulation IN CENTS and lands here exactly once — converting twice
/// is how a pitch envelope ends up half-height (I.3d++).
pub fn sidFreq(note: u8, cents: i32) u16 {
    const semis = @as(f64, @floatFromInt(@as(i32, note) - 70)) +
        @as(f64, @floatFromInt(cents)) / 100.0;
    const hz = 440.0 * @exp2(semis / 12.0);
    const reg = hz * 16777216.0 / PAL_CLOCK;
    if (!(reg > 0)) return 0; // NaN included
    if (reg >= 65535.0) return 65535;
    return @intFromFloat(reg);
}

/// The IT note markers a SYN cell can carry (the pattern's own
/// encoding, shared with the hybrid so transpose and dumps stay
/// uniform).
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

// -------------------------------------------------------------- the ring

/// Lock-free single-producer (UI) single-consumer (audio) command ring —
/// swjam's, one synth over. The UI thread never touches a register.
pub const CmdKind = enum(u8) { note_on = 1, note_off = 2, all_off = 3, patch = 4 };

const Ring = struct {
    const CAP = 32;
    buf: [CAP]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn push(self: *Ring, v: u32) bool {
        const tl = self.tail.load(.monotonic);
        const hd = self.head.load(.acquire);
        if (tl -% hd >= CAP) return false; // full: drop (jam events are best-effort)
        self.buf[tl % CAP].store(v, .monotonic);
        self.tail.store(tl +% 1, .release);
        return true;
    }

    fn pop(self: *Ring) ?u32 {
        const hd = self.head.load(.monotonic);
        const tl = self.tail.load(.acquire);
        if (hd == tl) return null;
        const v = self.buf[hd % CAP].load(.monotonic);
        self.head.store(hd +% 1, .release);
        return v;
    }
};

fn cmd(kind: CmdKind, a: u8, b: u8) u32 {
    return (@as(u32, @intFromEnum(kind)) << 24) | (@as(u32, b) << 8) | a;
}

// --------------------------------------------------------------- the slot

/// One DUST slot's runtime: the note it is holding, the registers it
/// last wrote, and the ring the keyboard talks through. The reSID
/// instance behind it belongs to `dustrack.zig`; this object only ever
/// emits `(reg, val, src)`.
pub const Slot = struct {
    /// THE BANK, LIVE (s44): a pointer into the session's own array, so
    /// an edit is audible on the next note with no rebuild and no copy
    /// to fall behind. Null = nothing armed yet.
    bank: ?*const [PATCHES]Patch = null,
    /// The slot's CURRENT PATCH (§6.1) — the ins column sets it at
    /// note-on, the editor sets it by hand, the `.zon` saves it. One
    /// fact, the slot owns it, last writer wins.
    patch_idx: u8 = 0,

    write_fn: WriteFn = nullWrite,
    write_ctx: *anyopaque = &null_ctx,

    /// The held note (IT encoding) and whether its gate is up.
    note: u8 = 0,
    gate: bool = false,
    /// The chip model the instance is currently built/switched to —
    /// the rack compares it against the patch at note-on.
    model: rig.Model = .mos6581,

    /// Last value written per register, and whether it was ever
    /// written. WRITE-ON-CHANGE (§4.3): a register write is emitted
    /// only when the value actually differs, so a smooth LFO on a
    /// 12-bit pulse width writes nearly every tick and a slow one on a
    /// 4-bit resonance almost never. The write budget bounds itself.
    shadow: [25]u8 = @splat(0),
    shadow_set: [25]bool = @splat(false),

    ring: Ring = .{},
    /// UI sets it on arm/park/stop; the audio thread silences the chip
    /// and forgets every held value at the next span head.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The UI's note flash — bumped by a real note start only.
    note_trig: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// What the UI draws in the rack and on the strip: the patch that
    /// last sounded, published from the audio thread.
    patch_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    // ---- UI-thread producers -------------------------------------

    pub fn pushNoteOn(self: *Slot, note: u8, ins: u8) void {
        if (note == 0 or note > 120) return;
        _ = self.ring.push(cmd(.note_on, note, ins));
    }
    pub fn pushNoteOff(self: *Slot, note: u8) void {
        _ = self.ring.push(cmd(.note_off, note, 0));
    }
    pub fn pushAllOff(self: *Slot) void {
        _ = self.ring.push(cmd(.all_off, 0, 0));
    }
    /// Point the slot at another D## without playing anything (the
    /// editor's selector, and a `.zon` reopening a project).
    pub fn pushPatch(self: *Slot, idx: u8) void {
        _ = self.ring.push(cmd(.patch, idx, 0));
    }

    // ---- audio-thread consumer -----------------------------------

    /// Drain the ring. Called at a span head, before anything renders.
    /// A PENDING RESET IS TAKEN BY WHOEVER REACHES IT FIRST, and both
    /// roads reach it before their own event — which is the whole
    /// point. The transport's restart (F5/F6/stop) stores the request
    /// on the UI's word and the PLAYER dispatches row 0 in the SAME
    /// render call, so a reset applied at the rack's span head would
    /// land AFTER the note it was meant to precede: gate up, then
    /// silence, one span later. That is a CLICK where a note should be
    /// (m64, s82: "the first note is not audible... it appears the DUST
    /// synthesizer needs time to warm up" — it did not; it was being
    /// switched off a hair after being switched on, and only on the
    /// first row after a start, which is why a LOOP played it fine).
    fn takeReset(self: *Slot) void {
        if (!self.reset_request.swap(false, .acq_rel)) return;
        while (self.ring.pop()) |_| {} // stale intents die with the world
        self.silence();
    }

    pub fn drain(self: *Slot) void {
        self.takeReset();
        while (self.ring.pop()) |raw| {
            const kind: CmdKind = @enumFromInt(@as(u8, @truncate(raw >> 24)));
            const a: u8 = @truncate(raw);
            const b: u8 = @truncate(raw >> 8);
            switch (kind) {
                .note_on => self.noteOn(a, b),
                // a release only answers the note that is actually held:
                // lifting an old key must not cut the new one
                .note_off => if (a == 0 or a == self.note) self.noteOff(),
                .all_off => self.noteOff(),
                .patch => self.selectPatch(a),
            }
        }
    }

    /// The patch this slot plays right now. Null when nothing is wired
    /// or the patch names an engine this build does not know (§4.2) —
    /// both mean "make no sound", never "make the wrong one".
    pub fn patch(self: *const Slot) ?*const Patch {
        const bank = self.bank orelse return null;
        const p = &bank[@min(self.patch_idx, PATCHES - 1)];
        if (p.engine != ENGINE_DUST_V1) return null;
        return p;
    }

    pub fn selectPatch(self: *Slot, idx: u8) void {
        if (idx >= PATCHES) return;
        self.patch_idx = idx;
        self.patch_pub.store(idx, .monotonic);
    }

    /// The write funnel. Everything DUST puts on the chip goes through
    /// here: one shadow compare, one attribution, one call.
    fn put(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        if (self.shadow_set[reg] and self.shadow[reg] == val) return;
        self.shadow[reg] = val;
        self.shadow_set[reg] = true;
        self.write_fn(self.write_ctx, reg, val, src);
    }

    /// Force a register out even when the shadow agrees — the gate's
    /// own need: a retrigger writes gate-off and gate-on inside one
    /// span, and reSID's envelope generator acts on the WRITE, not on
    /// the value (EnvelopeGenerator::writeCONTROL_REG), so the pair is
    /// a real RELEASE->ATTACK transition and neither half may be
    /// swallowed by a compare.
    fn putForce(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        self.shadow[reg] = val;
        self.shadow_set[reg] = true;
        self.write_fn(self.write_ctx, reg, val, src);
    }

    /// Gate is a HELD VALUE (§4.3): bit 0 of the control register
    /// cannot be written on its own, so every control write composites
    /// it — `ctrl = (wave & 0xFE) | held_gate`.
    fn ctrlByte(wave: u8, gate: bool) u8 {
        return (wave & 0xFE) | @intFromBool(gate);
    }

    /// Everything off, every held value forgotten. Safe before audio
    /// starts and at any span head.
    pub fn silence(self: *Slot) void {
        self.note = 0;
        self.gate = false;
        self.shadow_set = @splat(false);
        for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .reset);
        self.putForce(24, 0, .reset); // volume + filter mode
    }

    pub fn noteOn(self: *Slot, note: u8, ins: u8) void {
        // the ins column is a PATCH ADDRESS (D01..D20 hex); $00 keeps
        // whatever the slot is already pointing at (§5.2)
        if (ins != 0) self.selectPatch(ins - 1);
        switch (note) {
            NOTE_OFF, NOTE_FADE => return self.noteOff(),
            NOTE_CUT => return self.cut(),
            else => {},
        }
        if (note == 0 or note > 120) return;
        const p = self.patch() orelse return;

        // THE RETRIGGER, honestly: drop the gate first so reSID's
        // envelope generator sees RELEASE -> ATTACK. Both writes land
        // in the same span, which is what makes it a retrigger and not
        // a click. (Hard restart — a real one, over its own frames —
        // is XIII.d.)
        if (self.gate) {
            for (0..3) |v| {
                if (!p.voice_enable[v]) continue;
                self.putForce(@intCast(v * 7 + 4), ctrlByte(p.wave[v], false), .note_off);
            }
        }

        self.note = note;
        self.gate = true;
        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            if (!p.voice_enable[v]) {
                self.put(base + 4, 0, .patch);
                continue;
            }
            const f = sidFreq(note, p.detune_cents[v]);
            self.put(base + 0, @truncate(f), .note_on);
            self.put(base + 1, @truncate(f >> 8), .note_on);
            const pw = @min(p.pw[v], 4095);
            self.put(base + 2, @truncate(pw), .patch);
            self.put(base + 3, @truncate(pw >> 8), .patch);
            self.put(base + 5, @truncate(p.adsr[v] >> 8), .patch);
            self.put(base + 6, @truncate(p.adsr[v]), .patch);
            self.putForce(base + 4, ctrlByte(p.wave[v], true), .note_on);
        }
        self.writeCommon(p);
        const nt = &self.note_trig;
        nt.store(nt.load(.monotonic) +% 1, .monotonic);
    }

    /// `===` / `~~~`: drop the gate and let the chip's own RELEASE run.
    pub fn noteOff(self: *Slot) void {
        if (!self.gate) return;
        self.gate = false;
        const p = self.patch() orelse {
            for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
            return;
        };
        for (0..3) |v| {
            if (!p.voice_enable[v]) continue;
            self.putForce(@intCast(v * 7 + 4), ctrlByte(p.wave[v], false), .note_off);
        }
    }

    /// `^^^`: the waveform goes with the gate — a cut, not a release.
    pub fn cut(self: *Slot) void {
        self.gate = false;
        self.note = 0;
        for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
    }

    /// The chip-wide registers: cutoff, resonance + routing, mode +
    /// volume. Written at note-on for now; XIII.b's filter table takes
    /// the first three over, and the volume becomes a mod destination.
    fn writeCommon(self: *Slot, p: *const Patch) void {
        const fc = @min(p.filter.cutoff, 2047);
        self.put(21, @truncate(fc & 0x07), .common); // FC lo: 3 bits
        self.put(22, @truncate(fc >> 3), .common); // FC hi: 8 bits
        self.put(23, (@as(u8, p.filter.resonance) << 4) |
            @as(u8, p.filter.route), .common);
        var mode: u8 = @as(u8, p.volume);
        if (p.filter.lp) mode |= 0x10;
        if (p.filter.bp) mode |= 0x20;
        if (p.filter.hp) mode |= 0x40;
        self.put(24, mode, .common);
    }

    /// One SYN cell, at the row's tick boundary. The player hands the
    /// fields over verbatim; the dialect (§5.2) lives here.
    pub fn row(self: *Slot, note: u8, ins: u8) void {
        // BEFORE the note, never after it (see `takeReset`)
        self.takeReset();
        if (note == 0) {
            // an ins column on its own re-points the slot without
            // retriggering — the same gesture the editor's selector makes
            if (ins != 0) self.selectPatch(ins - 1);
            return;
        }
        self.noteOn(note, ins);
    }
};

// ---------------------------------------------------------- the DC blocker

/// A one-pole DC blocker per slot (§4.1). reSID's own external filter
/// already high-passes at ~16.7 Hz (vendor/resid/extfilt.cc:39), so
/// this is the SECOND line and it is deliberately gentler: what it is
/// for is the register-rate motion DUST makes and a C64 never did —
/// gate trains at grain rates (XIII.d) and audio-rate table scans
/// (XIII.b) both park energy below hearing, and a slot that drifts
/// takes headroom from the whole mix.
pub const DC_HZ: f32 = 5.0;

pub const DcBlock = struct {
    r: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,

    pub fn config(self: *DcBlock, sample_rate: u32) void {
        const fs: f32 = @floatFromInt(@max(sample_rate, 1));
        self.r = 1.0 - (2.0 * std.math.pi * DC_HZ / fs);
    }

    pub fn reset(self: *DcBlock) void {
        self.x1 = 0;
        self.y1 = 0;
    }

    pub fn process(self: *DcBlock, buf: []f32) void {
        var x1 = self.x1;
        var y1 = self.y1;
        const r = self.r;
        for (buf) |*s| {
            const x = s.*;
            const y = x - x1 + r * y1;
            x1 = x;
            y1 = y;
            s.* = y;
        }
        // denormal guard, the dsp.zig house rule
        if (@abs(y1) < 1e-20) y1 = 0;
        self.x1 = x1;
        self.y1 = y1;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

const Cap = struct {
    regs: [25]u8 = @splat(0),
    srcs: [25]Src = @splat(.reset),
    log: [256]struct { reg: u8, val: u8, src: Src } = undefined,
    n: usize = 0,

    fn write(ctx: *anyopaque, reg: u8, val: u8, src: Src) void {
        const self: *Cap = @ptrCast(@alignCast(ctx));
        if (reg < 25) {
            self.regs[reg] = val;
            self.srcs[reg] = src;
        }
        if (self.n < self.log.len) {
            self.log[self.n] = .{ .reg = reg, .val = val, .src = src };
            self.n += 1;
        }
    }
    fn count(self: *const Cap, reg: u8) usize {
        var k: usize = 0;
        for (self.log[0..self.n]) |w| {
            if (w.reg == reg) k += 1;
        }
        return k;
    }
};

fn testSlot(cap: *Cap, bank: *const [PATCHES]Patch) Slot {
    return .{ .bank = bank, .write_fn = Cap.write, .write_ctx = cap };
}

test "the default patch is what a blank D## is, and it makes a sound" {
    const p = defaultPatch();
    try t.expect(p.isBlank()); // empty IS the default (the slot law)
    try t.expectEqualStrings("THREE SAWS", p.nameTrim());
    try t.expectEqual(ENGINE_DUST_V1, p.engine);
    // three enabled saw voices, detuned — silence is not a default
    for (0..3) |v| {
        try t.expect(p.voice_enable[v]);
        try t.expectEqual(@as(u8, 0x20), p.wave[v]); // sawtooth, gate clear
    }
    try t.expect(p.detune_cents[1] != p.detune_cents[2]);
    try t.expectEqual(@as(u4, 15), p.volume);
    // ... and one moved knob is no longer blank
    var q = p;
    q.pw[0] = 1000;
    try t.expect(!q.isBlank());
}

test "sidFreq: A-5 is 440 Hz on a PAL clock, cents are exact, rails hold" {
    // 440 Hz * 2^24 / 985248 = 7492.5
    try t.expectEqual(@as(u16, 7492), sidFreq(70, 0));
    // an octave up doubles the register, an octave down halves it
    try t.expectEqual(@as(u16, 14985), sidFreq(82, 0));
    try t.expectEqual(@as(u16, 3746), sidFreq(58, 0));
    // +100 cents == +1 semitone, to the register
    try t.expectEqual(sidFreq(71, 0), sidFreq(70, 100));
    // ... and the detune the default patch asks for is a real move, and
    // a small one: nine cents is well under a quarter of a semitone
    const semitone = sidFreq(71, 0) - sidFreq(70, 0);
    const detune = sidFreq(70, 9) - sidFreq(70, 0);
    try t.expect(detune > 0 and detune < semitone / 4);
    // the top of the range clamps instead of wrapping
    try t.expectEqual(@as(u16, 65535), sidFreq(120, 0));
    try t.expect(sidFreq(1, 0) > 0);
}

test "note on: three detuned voices, one gate, the patch's own registers" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1); // C-5 through patch D01
    const p = defaultPatch();
    for (0..3) |v| {
        const b = v * 7;
        const f = sidFreq(61, p.detune_cents[v]);
        try t.expectEqual(@as(u8, @truncate(f)), cap.regs[b + 0]);
        try t.expectEqual(@as(u8, @truncate(f >> 8)), cap.regs[b + 1]);
        try t.expectEqual(@as(u8, 0x21), cap.regs[b + 4]); // saw + GATE
        try t.expectEqual(@as(u8, 0x08), cap.regs[b + 5]); // AD
        try t.expectEqual(@as(u8, 0xC8), cap.regs[b + 6]); // SR
    }
    // the three voices really are at three different pitches
    try t.expect(cap.regs[0] != cap.regs[7] or cap.regs[1] != cap.regs[8]);
    try t.expectEqual(@as(u8, 15), cap.regs[24] & 0x0F); // volume
    try t.expectEqual(Src.note_on, cap.srcs[4]); // attribution rides along

    // note off releases (waveform stays, gate drops); cut takes both
    s.noteOff();
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
    s.noteOn(61, 0);
    s.cut();
    try t.expectEqual(@as(u8, 0x00), cap.regs[4]);
}

test "write-on-change: the same note twice writes the gate, not the world" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    const freq_writes = cap.count(0);
    const adsr_writes = cap.count(5);
    cap.n = 0;
    s.noteOn(61, 1); // the identical note again

    // frequency and ADSR did not move, so they are not on the wire...
    try t.expectEqual(@as(usize, 0), cap.count(0));
    try t.expectEqual(@as(usize, 0), cap.count(5));
    try t.expect(freq_writes > 0 and adsr_writes > 0);
    // ... but the GATE went down and up again: that pair IS the
    // retrigger, and reSID acts on the write, not on the value
    try t.expectEqual(@as(usize, 2), cap.count(4));
    try t.expectEqual(@as(u8, 0x20), cap.log[0].val);
    try t.expectEqual(@as(u8, 0x21), cap.log[cap.n - 1].val);
}

test "the ins column is a patch address; $00 keeps the current one" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[2].pw[0] = 1234; // D03 is somebody else
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.row(61, 3); // D03
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    try t.expectEqual(@as(u8, @truncate(@as(u16, 1234))), cap.regs[2]);
    s.row(64, 0); // no ins: same patch
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    // an ins column with no note re-points without playing
    const before = cap.n;
    s.row(0, 1);
    try t.expectEqual(@as(u8, 0), s.patch_idx);
    try t.expectEqual(before, cap.n);
    // out of range is refused rather than wrapped onto a stranger
    s.selectPatch(200);
    try t.expectEqual(@as(u8, 0), s.patch_idx);
}

test "an unknown engine byte plays nothing at all" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].engine = 99; // a patch from a DUST we have not written yet
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    try t.expectEqual(@as(usize, 0), cap.n); // silence, never a guess
}

test "the ring: the UI thread's notes arrive at the next drain" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.pushNoteOn(61, 1);
    try t.expectEqual(@as(usize, 0), cap.n); // nothing on the wire yet
    s.drain();
    try t.expect(cap.regs[4] & 1 == 1); // ... and now it plays

    // a release for a note that is NOT held leaves the held one alone
    s.pushNoteOff(62);
    s.drain();
    try t.expect(cap.regs[4] & 1 == 1);
    s.pushNoteOff(61);
    s.drain();
    try t.expect(cap.regs[4] & 1 == 0);

    // reset_request drops queued intents and silences the chip
    s.pushNoteOn(61, 1);
    s.reset_request.store(true, .release);
    s.drain();
    try t.expectEqual(@as(u8, 0), cap.regs[4]);
    s.drain();
    try t.expectEqual(@as(u8, 0), cap.regs[4]); // the note never arrived
}

test "the DC blocker passes audio and eats a constant" {
    var dc = DcBlock{};
    dc.config(48000);
    var buf: [4096]f32 = undefined;
    // a long constant decays to nothing...
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        buf = @splat(1.0);
        dc.process(&buf);
    }
    try t.expect(@abs(buf[buf.len - 1]) < 0.02);
    // ... while a 1 kHz tone survives it (5 Hz is far below the music)
    dc.reset();
    var tone: [480]f32 = undefined;
    for (&tone, 0..) |*s, i| {
        const ph = 2.0 * std.math.pi * 1000.0 *
            @as(f32, @floatFromInt(i)) / 48000.0;
        s.* = @sin(ph);
    }
    var peak: f32 = 0;
    dc.process(&tone);
    for (tone) |s| peak = @max(peak, @abs(s));
    try t.expect(peak > 0.99);
}
