//! DUSK — the wavetable synth's PURE CORE (block XIV, letter a).
//!
//! IT's own sample bank driven by DUST's modulation brain: a morphing
//! wavetable oscillator playing frames out of S## (or the BUILT-IN
//! table), a SID-nibble amp ADSR run in software, and a pool of NOTE
//! INSTANCES so a release tail sings under the next note — IT's
//! virtual-channel idea, rebuilt per slot. The authority is
//! `docs/DESIGN-DUSK.md`; m64's s93 rulings are its §2.
//!
//! PURE ZIG, like `dust.zig`: no cImport, no allocator, no clock —
//! unit-tested from the sid test root. Unlike DUST this core RENDERS
//! (there is no chip to write registers at): `Slot.render` fills a mono
//! span and `duskrack.zig` owns the frame memory, the DC blocker and
//! the bus. Everything the audio thread reads out of a `Patch` is a
//! fixed-size field read live from the session's bank (THE STALE JAM
//! law — no copies to fall behind); the FRAME DATA is the one deliberate
//! exception, DUSK-owned and rebuilt only in the device-stopped cycle.
//!
//! THE ADSR IS THE 6581'S, IN SOFTWARE (m64's s93 ruling: "DUST's cool
//! ADSR"). Same four nibbles, same `08C0` entry idiom, and the actual
//! chip timing: the rate-counter periods below are the chip facts every
//! SID datasheet prints (attack 0 = 2 ms .. F = 8 s; decay/release run
//! ~3x through the exponential ladder), counted here in samples against
//! the PAL clock the rest of the family measures by. The envelope is an
//! 8-bit counter with the chip's own piecewise slow-down thresholds —
//! the staircase on a long tail IS the family sound, on purpose.

const std = @import("std");
const rig = @import("rig.zig");

pub const MAX_SLOTS: usize = rig.MAX_DUSK; // 8
pub const PATCHES: usize = 32; // K01..K20 (hex)
pub const NAME_LEN: usize = 24;
/// Note instances per slot — a 4-voice chord over its predecessor's
/// tail is 8 oscillators; sixteen is roomy and still a rounding error
/// beside one reSID.
pub const POOL: usize = 16;

/// THE ENGINE-VERSION DISPATCH KEY (A38-A40's discipline, one bank
/// over): every K## patch carries it first; a patch riding an unknown
/// engine byte is LEFT ALONE — never played, never edited, saved
/// byte-verbatim.
pub const ENGINE_DUSK_V1: u8 = 1;

/// The family's clock: the envelope rate counters below are chip facts
/// measured in PAL cycles, and DUSK keeps their timing exact.
pub const PAL_CLOCK: f64 = 985248.0;

pub const AMP_MAX: u8 = 64;
pub const VEL_MAX: u8 = 64;

/// Frame-length rails. 2048 is the Polyend/Serum standard and the
/// default; 8 is where a "frame" stops being a waveform.
pub const FRAME_LEN_MIN: u16 = 8;
pub const FRAME_LEN_MAX: u16 = 4096;
pub const FRAME_LEN_DEFAULT: u16 = 2048;

// ------------------------------------------------------------ the patch

/// One K## patch — letter a's fields only; the letters add their own
/// (tables at b, filter at c, the mod matrix at d, the voice grid at e).
/// Every field defaults to the DEFAULT PATCH's value, so a blank K## IS
/// the default patch and omit-when-virgin serializes nothing.
pub const Patch = struct {
    /// TYPE + VERSION dispatch key, first (the DUST rule, §4.2 there).
    engine: u8 = ENGINE_DUSK_V1,
    name: [NAME_LEN]u8 = @splat(' '),
    /// S## the oscillator reads, 1-based. **$00 = the BUILT-IN morph
    /// table** (m64's s93 ruling 7): a blank patch must make a sound
    /// even in a fresh duet whose sample bank is empty.
    sample: u8 = 0,
    /// Samples per frame. `frames = sample_len / frame_len`, floored,
    /// the tail past the last whole frame ignored.
    frame_len: u16 = FRAME_LEN_DEFAULT,
    /// THE AMP ADSR, four nibbles drawn contiguous (`00F6`): attack,
    /// decay, sustain, release in the 6581's own dialect. The default
    /// sounds AND ends: 2 ms attack, full sustain, ~204 ms release —
    /// the saw-solo law, both halves.
    adsr: u16 = 0x00F6,
    /// LEVEL 0..64 (XIII.e+'s law, one engine over): the patch's own
    /// software gain, ramped, x1 skipped at 64. Balances the BANK; the
    /// strip's fader is still the console's.
    amp: u8 = AMP_MAX,
    /// THE MORPH (0..1): position along the frame axis, the one gesture
    /// IT structurally cannot make. Letter a it is the knob (live, per
    /// span); letter b makes it a table, letter d a mod destination.
    morph: f32 = 0.0,

    pub fn nameTrim(self: *const Patch) []const u8 {
        var end: usize = NAME_LEN;
        while (end > 0 and (self.name[end - 1] == ' ' or self.name[end - 1] == 0)) end -= 1;
        return self.name[0..end];
    }

    pub fn setName(self: *Patch, s: []const u8) void {
        self.name = @splat(' ');
        const n = @min(s.len, NAME_LEN);
        @memcpy(self.name[0..n], s[0..n]);
    }

    /// The slot law's emptiness predicate: blank = the default patch,
    /// field for field — absence in the `.zon` carries it exactly.
    pub fn isBlank(self: *const Patch) bool {
        return std.meta.eql(self.*, defaultPatch());
    }

    pub fn nibA(self: *const Patch) u4 {
        return @truncate(self.adsr >> 12);
    }
    pub fn nibD(self: *const Patch) u4 {
        return @truncate(self.adsr >> 8);
    }
    pub fn nibS(self: *const Patch) u4 {
        return @truncate(self.adsr >> 4);
    }
    pub fn nibR(self: *const Patch) u4 {
        return @truncate(self.adsr);
    }
};

pub fn defaultPatch() Patch {
    var p = Patch{};
    // name it after what it is; the rack shows this until you rename it.
    // Morph 0 on the built-in table is a SAW — the saw-solo echo — and
    // the tail is what the synth is named for.
    const n = "AFTERGLOW";
    @memcpy(p.name[0..n.len], n);
    return p;
}

// ------------------------------------------------------- the frame data

/// A wavetable the oscillator can play: `frames` frames of `frame_len`
/// samples, frame f at `data[f*frame_len ..]`. The rack builds these in
/// the DEVICE-STOPPED cycle (from S## PCM, or the built-in generator)
/// and hands the bank's worth to every slot; the audio thread only ever
/// READS them, and a swap rides the same stopped cycle that built them.
pub const FrameSet = struct {
    data: []const f32 = &.{},
    frame_len: u32 = 0,
    frames: u32 = 0,

    /// Can a note play this? An empty S## (or one too short for a
    /// single frame) renders SILENCE and the face says so — a receipt,
    /// not a mystery (DESIGN-DUSK §10).
    pub fn ok(self: *const FrameSet) bool {
        return self.frames > 0 and self.frame_len >= 2 and
            self.data.len >= self.frames * self.frame_len;
    }
};

/// THE BUILT-IN MORPH TABLE's geometry (s93 ruling 7): a band-limited
/// saw -> pulse -> sine morph, generated additively — no file, no
/// randomness, byte-identical forever. 64 harmonics keeps it bright
/// without inviting the alias floor up before mips land (XIV.b).
pub const BUILTIN_FRAMES: usize = 32;
pub const BUILTIN_FLEN: usize = 512;
pub const BUILTIN_HARMONICS: usize = 64;

/// Fill `data` (BUILTIN_FRAMES * BUILTIN_FLEN floats) with the built-in
/// table. Pure function of nothing; the rack allocates and calls once
/// per graph build. Harmonic AMPLITUDES are interpolated (not the
/// waveforms), so the morph moves through timbres instead of crossfading
/// two static shapes at the segment ends.
pub fn fillBuiltin(data: []f32) void {
    std.debug.assert(data.len >= BUILTIN_FRAMES * BUILTIN_FLEN);
    var peak: f32 = 0;
    for (0..BUILTIN_FRAMES) |f| {
        const mt = @as(f64, @floatFromInt(f)) / @as(f64, BUILTIN_FRAMES - 1);
        const frame = data[f * BUILTIN_FLEN ..][0..BUILTIN_FLEN];
        for (frame, 0..) |*v, i| {
            const x = @as(f64, @floatFromInt(i)) / @as(f64, BUILTIN_FLEN);
            var acc: f64 = 0;
            var k: usize = 1;
            while (k <= BUILTIN_HARMONICS) : (k += 1) {
                const kf = @as(f64, @floatFromInt(k));
                // saw: every harmonic at 1/k; square: odd at 1/k;
                // sine: fundamental only.
                const saw_a = 1.0 / kf;
                const sqr_a = if (k % 2 == 1) 1.0 / kf else 0.0;
                const sin_a: f64 = if (k == 1) 1.0 else 0.0;
                const a = if (mt < 0.5)
                    saw_a + (sqr_a - saw_a) * (mt * 2.0)
                else
                    sqr_a + (sin_a - sqr_a) * ((mt - 0.5) * 2.0);
                acc += a * @sin(2.0 * std.math.pi * kf * x);
            }
            v.* = @floatCast(acc);
        }
    }
    for (data[0 .. BUILTIN_FRAMES * BUILTIN_FLEN]) |v| peak = @max(peak, @abs(v));
    if (peak > 0) {
        const g = 0.95 / peak;
        for (data[0 .. BUILTIN_FRAMES * BUILTIN_FLEN]) |*v| v.* *= g;
    }
}

// ------------------------------------------------------------ note maths

/// IT internal note (1..120) + a cent offset -> Hz. The SAME anchor as
/// `dust.sidFreq` (IT note 70 is A-5 = 440 Hz), so a C-4 typed on a
/// DUSK column and a DUST column is the same pitch. ONE CONVERSION,
/// ONCE (the I.3d++ lesson): the caller sums everything in cents and
/// lands here exactly one time per note event.
pub fn noteHz(note: u8, cents: f64) f64 {
    const semis = @as(f64, @floatFromInt(@as(i32, note) - 70)) + cents / 100.0;
    return 440.0 * @exp2(semis / 12.0);
}

/// The IT note markers a DUSK cell can carry (shared encoding with the
/// whole grid, so transpose and dumps stay uniform).
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

/// One DUSK cell, as the synth reads it — the player converts from the
/// IT cell (this module stays pure, no `itf` import). Letter a reads
/// note and ins; vel/fx/param are carried so XIV.f can land without
/// reshaping the player's hand-over.
pub const Cell = struct {
    note: u8 = 0,
    /// the PATCH ADDRESS, K01..K20 as $01..$20; 0 = keep the current
    ins: u8 = 0,
    vel: ?u8 = null,
    fx: u8 = 0,
    param: u8 = 0,
};

// ------------------------------------------------------ the amp ADSR

/// The 6581's rate-counter periods, in PAL cycles per envelope step —
/// the datasheet's own table (attack times 2 ms..8 s = period * 256
/// cycles; decay/release run the same periods ~3x through the ladder).
pub const RATE_CYCLES: [16]u32 = .{
    9,     32,    63,    95,    149,   220,  267,  313,
    392,   977,   1954,  3126,  3907,  11720, 19532, 31251,
};

/// The exponential ladder: below each counter threshold the fall slows
/// by the next factor — the piecewise curve every SID release wears.
inline fn ladderDiv(level: u8) u32 {
    if (level > 0x5D) return 1;
    if (level > 0x36) return 2;
    if (level > 0x1A) return 4;
    if (level > 0x0E) return 8;
    if (level > 0x06) return 16;
    return 30;
}

pub const EnvStage = enum(u3) { idle, attack, decay, sustain, release };

/// One instance's envelope run: an 8-bit counter stepped on a fractional
/// sample accumulator (at 44.1 kHz a fast attack steps more than once
/// per sample — the while in `advance` spends them all).
pub const EnvRun = struct {
    stage: EnvStage = .idle,
    level: u8 = 0,
    /// samples until the next counter step (fractional: the chip steps
    /// on a ~1 MHz grid we are 22x coarser than)
    wait: f64 = 0,
    /// a cut in flight: run the release at the fastest nibble whatever
    /// the patch says — `^^^` must beat a 24 s tail, click-free
    fast: bool = false,
};

// ---------------------------------------------------------------- the ring

/// Lock-free single-producer (UI) single-consumer (audio) command ring —
/// dust's, one synth over. The UI thread never touches an instance.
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

// ------------------------------------------------------- the note instance

/// One sounding note: its own oscillator phase, its own envelope, its
/// own patch capture. THE SCOPE SPLIT (DESIGN-DUSK §8): everything here
/// is note-scoped; the slot owns only what every note shares.
pub const Inst = struct {
    env: EnvRun = .{},
    /// which K## this note plays — captured at note-on, read LIVE from
    /// the bank for every knob (morph, amp, ADSR nibbles), so an edit is
    /// audible on the sounding note with no rebuild
    patch_idx: u8 = 0,
    note: u8 = 0,
    /// steal order: the oldest NOTE goes whole, never a voice out of a
    /// chord (DESIGN-DUSK §8)
    born: u32 = 0,
    /// oscillator phase in samples through the frame, 0..frame_len
    phase: f64 = 0,
    /// phase increment per output sample — the ONE place a pitch became
    /// a rate, at note-on
    inc: f64 = 0,
    /// the frames this note reads — captured at note-on; any road that
    /// swaps sets rides the device-stopped cycle and resets the pool
    set: FrameSet = .{},
    /// the patch's LEVEL, ramped per sample (XIII.e+'s millisecond, per
    /// instance because two instances can ride two patches)
    amp_cur: f32 = 1.0,

    pub fn live(self: *const Inst) bool {
        return self.env.stage != .idle;
    }
    /// still held: gate up, not yet released
    pub fn held(self: *const Inst) bool {
        return switch (self.env.stage) {
            .attack, .decay, .sustain => true,
            else => false,
        };
    }
};

// --------------------------------------------------------------- the slot

pub const Slot = struct {
    /// THE BANK, LIVE (s44's law): a pointer into the session's own
    /// array, so an edit is audible on the sounding note. Null =
    /// nothing armed yet.
    bank: ?*const [PATCHES]Patch = null,
    /// The frame sets, one per K## (the rack owns the memory; index i
    /// serves patch i). Null until armed.
    sets: ?*const [PATCHES]FrameSet = null,
    /// The slot's CURRENT PATCH — the ins column sets it at note-on,
    /// the editor by hand, the `.zon` saves it. One fact, the slot owns
    /// it, last writer wins.
    patch_idx: u8 = 0,

    pool: [POOL]Inst = @splat(.{}),
    /// steal-order clock, bumped per note-on
    births: u32 = 0,

    sample_rate: f64 = 44100.0,
    /// reserved for the poly letter's per-note random phase — fixed per
    /// slot, never from a clock (THE DETERMINISM LAW)
    seed: u32 = 0x5EED_D05C,

    ring: Ring = .{},
    /// UI sets it on arm/park/stop; the audio thread silences the pool
    /// at the next span head. Taken BEFORE the event on BOTH roads (the
    /// drain and the row dispatch) — the s82 first-note-click law.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The UI's note flash — bumped by a real note start only.
    note_trig: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// What the rack list and the strip show: the patch that last
    /// sounded, published from the audio thread.
    patch_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Sounding instances right now — the VOICE face's pool readout.
    live_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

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
    /// Point the slot at another K## without playing anything (the
    /// editor's selector, and a `.zon` reopening a project).
    pub fn pushPatch(self: *Slot, idx: u8) void {
        _ = self.ring.push(cmd(.patch, idx, 0));
    }

    // ---- audio-thread consumer -----------------------------------

    /// A PENDING RESET IS TAKEN BY WHOEVER REACHES IT FIRST, before
    /// their own event — dust's s82 lesson verbatim: the transport's
    /// restart and row 0's note-on land in the same render call.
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
                // a keyed release only answers a note actually held:
                // the jam fan-out sends the lifted key to every slot,
                // and lifting an old key must not cut the new one
                // (dust's own rule, instance-shaped)
                .note_off => if (a == 0) self.noteOff() else self.noteOffKey(a),
                .all_off => self.releaseAll(),
                .patch => self.selectPatch(a),
            }
        }
    }

    /// The patch this slot plays right now. Null when nothing is wired
    /// or the patch rides an engine this build does not know — both
    /// mean "make no sound", never "make the wrong one".
    pub fn patch(self: *const Slot) ?*const Patch {
        const bank = self.bank orelse return null;
        const p = &bank[@min(self.patch_idx, PATCHES - 1)];
        if (p.engine != ENGINE_DUSK_V1) return null;
        return p;
    }

    pub fn selectPatch(self: *Slot, idx: u8) void {
        if (idx >= PATCHES) return;
        self.patch_idx = idx;
        self.patch_pub.store(idx, .monotonic);
    }

    /// The row dispatch — the player hands the cell over at the row's
    /// own tick boundary. `takeReset` runs FIRST (the other road).
    pub fn row(self: *Slot, c: Cell) void {
        self.takeReset();
        switch (c.note) {
            0 => if (c.ins != 0) self.selectPatch(c.ins - 1),
            NOTE_OFF, NOTE_FADE => self.noteOff(),
            NOTE_CUT => self.cutAll(),
            else => if (c.note <= 120) self.noteOn(c.note, c.ins),
        }
    }

    fn claim(self: *Slot) *Inst {
        // an idle instance first; else STEAL THE OLDEST NOTE WHOLE — a
        // chord losing one finger mid-tail sounds broken in a way nobody
        // can diagnose (DESIGN-DUSK §8)
        for (&self.pool) |*i| {
            if (!i.live()) return i;
        }
        var oldest: *Inst = &self.pool[0];
        var best_age: u32 = 0;
        for (&self.pool) |*i| {
            const age = self.births -% i.born; // wrap-safe ordering
            if (age >= best_age) {
                best_age = age;
                oldest = i;
            }
        }
        return oldest;
    }

    /// A note-on: the held instance goes into RELEASE (its tail sings
    /// under the newcomer — the overlap that IS the polyphony's first
    /// half), and a fresh instance starts from silence.
    pub fn noteOn(self: *Slot, note: u8, ins: u8) void {
        if (ins != 0) self.selectPatch(ins - 1);
        const p = self.patch() orelse return;
        const sets = self.sets orelse return;
        const set = &sets[@min(self.patch_idx, PATCHES - 1)];
        // the previous note ends the way a note ends: by its release
        for (&self.pool) |*i| {
            if (i.held()) self.release(i);
        }
        const inst = self.claim();
        self.births +%= 1;
        inst.* = .{
            .patch_idx = self.patch_idx,
            .note = note,
            .born = self.births,
            .phase = 0,
            .inc = noteHz(note, 0) * @as(f64, @floatFromInt(set.frame_len)) / self.sample_rate,
            .set = set.*,
            .amp_cur = @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) / AMP_MAX,
            .env = .{ .stage = .attack, .level = 0, .wait = 0 },
        };
        if (!inst.set.ok()) {
            // an empty S## renders SILENCE (the face says why) — the
            // instance never starts, so the pool is not spent on it
            inst.env = .{};
            return;
        }
        _ = self.note_trig.fetchAdd(1, .monotonic);
        self.patch_pub.store(self.patch_idx, .monotonic);
    }

    /// `===` — the newest held instance lets go; its own release nibble
    /// carries it out.
    pub fn noteOff(self: *Slot) void {
        var newest: ?*Inst = null;
        var best_age: u32 = std.math.maxInt(u32);
        for (&self.pool) |*i| {
            if (!i.held()) continue;
            const age = self.births -% i.born;
            if (age < best_age) {
                best_age = age;
                newest = i;
            }
        }
        if (newest) |i| self.release(i);
    }

    /// A KEYED release (the jam's): only instances holding THIS note let
    /// go. A release meant for another key is free.
    fn noteOffKey(self: *Slot, note: u8) void {
        for (&self.pool) |*i| {
            if (i.held() and i.note == note) self.release(i);
        }
    }

    /// Every held instance lets go (SH+SPACE's all-notes-off) — a
    /// RELEASE, not a cut: the tails carry themselves out.
    pub fn releaseAll(self: *Slot) void {
        for (&self.pool) |*i| {
            if (i.held()) self.release(i);
        }
    }

    /// `^^^` — every instance runs its release at the FASTEST nibble
    /// (~6 ms): beats any tail, and cannot click the way a hard zero
    /// would.
    pub fn cutAll(self: *Slot) void {
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            i.env.stage = .release;
            i.env.fast = true;
            i.env.wait = 0;
        }
    }

    fn release(self: *Slot, i: *Inst) void {
        _ = self;
        i.env.stage = .release;
        i.env.wait = 0;
    }

    /// Everything gone NOW — arm, park, transport reset. The hard stop
    /// (a restart is about to retrigger over it; the audible case is
    /// covered by the s82 ordering, not by a fade).
    pub fn silence(self: *Slot) void {
        for (&self.pool) |*i| i.* = .{};
        self.live_pub.store(0, .monotonic);
    }

    pub fn anyLive(self: *const Slot) bool {
        for (&self.pool) |*i| {
            if (i.live()) return true;
        }
        return false;
    }

    // ---- the envelope, per sample --------------------------------

    /// Samples per envelope counter step for a nibble, at this slot's
    /// rate — the chip's period table re-based from PAL cycles.
    inline fn stepSamples(self: *const Slot, nib: u4) f64 {
        return @as(f64, @floatFromInt(RATE_CYCLES[nib])) * self.sample_rate / PAL_CLOCK;
    }

    /// Advance one instance's envelope by one sample; returns the gain
    /// AFTER the step. Fractional accumulator: a fast attack steps more
    /// than once per output sample and the while spends them all.
    fn envAdvance(self: *Slot, i: *Inst, p: *const Patch) f32 {
        var e = &i.env;
        if (e.stage == .idle) return 0;
        e.wait -= 1.0;
        while (e.wait <= 0) {
            switch (e.stage) {
                .idle => break,
                .attack => {
                    if (e.level == 255) {
                        e.stage = .decay;
                        e.wait += self.stepSamples(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                    } else {
                        e.level += 1;
                        e.wait += self.stepSamples(p.nibA());
                    }
                },
                .decay => {
                    const sus: u8 = @as(u8, p.nibS()) * 17;
                    if (e.level <= sus) {
                        e.stage = .sustain;
                        break;
                    }
                    e.level -= 1;
                    e.wait += self.stepSamples(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
                .sustain => break, // holds until noteOff; costs nothing
                .release => {
                    if (e.level == 0) {
                        e.stage = .idle;
                        break;
                    }
                    e.level -= 1;
                    const nib: u4 = if (e.fast) 0 else p.nibR();
                    e.wait += self.stepSamples(nib) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
            }
        }
        if (e.stage == .sustain) {
            // a live sustain EDIT can only lower it, the chip's own way
            const sus: u8 = @as(u8, p.nibS()) * 17;
            if (e.level > sus) {
                e.stage = .decay;
                e.wait = self.stepSamples(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
            }
        }
        return @as(f32, @floatFromInt(e.level)) / 255.0;
    }

    // ---- the oscillator ------------------------------------------

    /// Render `out.len` mono samples, ADDING into `out`. The rack hands
    /// spans already cut at tick boundaries (the player's own geometry),
    /// so there is nothing to sub-slice until the tables land (XIV.b).
    pub fn render(self: *Slot, out: []f32) void {
        const bank = self.bank orelse return;
        var live: u8 = 0;
        for (&self.pool) |*inst| {
            if (!inst.live()) continue;
            const p = &bank[@min(inst.patch_idx, PATCHES - 1)];
            if (p.engine != ENGINE_DUSK_V1) {
                // the bank slot changed engines under a sounding note:
                // LEFT ALONE means silence, never a misread
                inst.env = .{};
                continue;
            }
            const set = &inst.set;
            if (!set.ok()) {
                inst.env = .{};
                continue;
            }
            live += 1;
            const fl = set.frame_len;
            const flf = @as(f64, @floatFromInt(fl));
            // THE MORPH KNOB IS LIVE: read once per span, a blend
            // between the two adjacent frames — a morph is a crossfade,
            // never a jump (DESIGN-DUSK §5).
            const mpos = std.math.clamp(p.morph, 0.0, 1.0) *
                @as(f32, @floatFromInt(set.frames - 1));
            const f0: u32 = @intFromFloat(mpos);
            const f1: u32 = @min(f0 + 1, set.frames - 1);
            const ff: f32 = mpos - @as(f32, @floatFromInt(f0));
            const base0 = set.data[@as(usize, f0) * fl ..][0..fl];
            const base1 = set.data[@as(usize, f1) * fl ..][0..fl];
            // the patch's LEVEL, ramped over ~1 ms (XIII.e+'s law): a
            // knob that jumps is a click
            const amp_tgt = @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) / AMP_MAX;
            const amp_d: f32 = 1000.0 / @as(f32, @floatCast(self.sample_rate));
            for (out) |*o| {
                const g = self.envAdvance(inst, p);
                if (inst.env.stage == .idle) break;
                const ia: u32 = @intFromFloat(inst.phase);
                const ib: u32 = if (ia + 1 >= fl) 0 else ia + 1;
                const pf: f32 = @floatCast(inst.phase - @as(f64, @floatFromInt(ia)));
                const s0 = base0[ia] + (base0[ib] - base0[ia]) * pf;
                const s1 = base1[ia] + (base1[ib] - base1[ia]) * pf;
                var a = inst.amp_cur;
                if (a != amp_tgt) {
                    a = if (a < amp_tgt)
                        @min(a + amp_d, amp_tgt)
                    else
                        @max(a - amp_d, amp_tgt);
                    inst.amp_cur = a;
                }
                o.* += (s0 + (s1 - s0) * ff) * g * a;
                inst.phase += inst.inc;
                if (inst.phase >= flf) inst.phase -= flf;
                if (inst.phase >= flf or inst.phase < 0) inst.phase = 0; // rail: absurd inc
            }
        }
        self.live_pub.store(live, .monotonic);
    }
};

// ---------------------------------------------------------- the DC block

/// One-pole DC blocker, dust's twin (a drum break scanned as frames can
/// carry real offset; the built-in table does not, and then this is
/// arithmetic that changes nothing).
pub const DC_HZ: f32 = 5.0;

pub const DcBlock = struct {
    r: f32 = 0.999,
    x1: f32 = 0,
    y1: f32 = 0,

    pub fn config(self: *DcBlock, sample_rate: u32) void {
        const sr = @as(f32, @floatFromInt(@max(sample_rate, 1)));
        self.r = 1.0 - (2.0 * std.math.pi * DC_HZ / sr);
    }
    pub fn reset(self: *DcBlock) void {
        self.x1 = 0;
        self.y1 = 0;
    }
    pub fn process(self: *DcBlock, buf: []f32) void {
        var x1 = self.x1;
        var y1 = self.y1;
        const r = self.r;
        for (buf) |*v| {
            const x = v.*;
            const y = x - x1 + r * y1;
            x1 = x;
            y1 = y;
            v.* = y;
        }
        self.x1 = x1;
        self.y1 = y1;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

fn testSet(data: []const f32, frame_len: u32) FrameSet {
    return .{
        .data = data,
        .frame_len = frame_len,
        .frames = @intCast(data.len / frame_len),
    };
}

/// A slot wired to a bank and a one-patch set, for the pins below.
const TestBed = struct {
    bank: [PATCHES]Patch = @splat(defaultPatch()),
    sets: [PATCHES]FrameSet = @splat(.{}),
    slot: Slot = .{},

    fn wire(self: *TestBed, set: FrameSet) void {
        for (&self.sets) |*s| s.* = set;
        self.slot = .{ .bank = &self.bank, .sets = &self.sets, .sample_rate = 44100.0 };
    }
};

test "dusk: note anchor matches dust (IT note 70 = A-5 = 440 Hz)" {
    try t.expectApproxEqAbs(@as(f64, 440.0), noteHz(70, 0), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 880.0), noteHz(82, 0), 1e-6);
    try t.expectApproxEqAbs(@as(f64, 440.0 * std.math.pow(f64, 2.0, 1.0 / 1200.0)), noteHz(70, 1), 1e-6);
}

test "dusk: a blank K## IS the default patch, and it is named" {
    const p = defaultPatch();
    try t.expect(p.isBlank());
    try t.expectEqualStrings("AFTERGLOW", p.nameTrim());
    try t.expectEqual(@as(u16, 0x00F6), p.adsr);
    var q = defaultPatch();
    q.morph = 0.5;
    try t.expect(!q.isBlank());
}

test "dusk: the default patch SOUNDS and ENDS (the saw-solo law, both halves)" {
    const flat: [64]f32 = @splat(0.5); // one DC-ish frame: enough to see the envelope
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.slot.noteOn(70, 0);
    var buf: [512]f32 = @splat(0);
    bed.slot.render(&buf);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.05); // sounds (2 ms attack is done inside 512 samples)
    bed.slot.noteOff();
    // R=6 is ~204 ms of ladder; render 300 ms and demand silence + idle
    var left: usize = 44100 * 3 / 10;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        bed.slot.render(chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    bed.slot.render(&tail);
    for (tail) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk: attack 0 reaches full in ~2.3 ms and level tracks the ladder" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00F0; // A=0 D=0 S=F R=0
    bed.slot.noteOn(70, 0);
    // 2.34 ms at 44.1k is ~103 samples; by 150 the attack must be done
    var buf: [150]f32 = @splat(0);
    bed.slot.render(&buf);
    try t.expectEqual(@as(u8, 255), bed.slot.pool[0].env.level);
    try t.expectEqual(EnvStage.sustain, bed.slot.pool[0].env.stage);
}

test "dusk: a release tail SINGS UNDER the next note (two live instances)" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.noteOn(70, 0);
    var buf: [256]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.noteOn(74, 0); // sends the first into release, starts the second
    var n: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.live()) n += 1;
    }
    try t.expectEqual(@as(usize, 2), n);
    var held: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.held()) held += 1;
    }
    try t.expectEqual(@as(usize, 1), held); // exactly the newcomer
}

test "dusk: ^^^ beats a 24-second tail in milliseconds" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00FF; // R=F: 24 s of ladder
    bed.slot.noteOn(70, 0);
    var buf: [256]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.cutAll();
    // the fast release is nibble 0: ~18 ms of ladder, give it 30 ms
    var left: usize = 44100 * 3 / 100;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        bed.slot.render(chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
}

test "dusk: the pool steals the OLDEST note whole" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00FF; // long tails so every instance stays live
    var k: u8 = 0;
    while (k < POOL + 2) : (k += 1) {
        bed.slot.noteOn(40 + k, 0);
        var buf: [16]f32 = @splat(0);
        bed.slot.render(&buf);
    }
    var lowest_note: u8 = 255;
    var live: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (!i.live()) continue;
        live += 1;
        lowest_note = @min(lowest_note, i.note);
    }
    try t.expectEqual(POOL, live);
    // notes 40 and 41 were stolen; 42 survives as the oldest
    try t.expectEqual(@as(u8, 42), lowest_note);
}

test "dusk: the morph knob blends adjacent frames" {
    // two frames: all -1 and all +1; morph half-way reads 0
    var data: [16]f32 = undefined;
    for (data[0..8]) |*v| v.* = -1.0;
    for (data[8..16]) |*v| v.* = 1.0;
    var bed = TestBed{};
    bed.wire(testSet(&data, 8));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].morph = 0.5;
    bed.slot.noteOn(70, 0);
    // run the attack out, then look at the raw blend
    var warm: [256]f32 = @splat(0);
    bed.slot.render(&warm);
    var buf: [32]f32 = @splat(0);
    bed.slot.render(&buf);
    for (buf) |v| try t.expectApproxEqAbs(@as(f32, 0.0), v, 1e-5);
    bed.bank[0].morph = 1.0; // live knob: the same note now reads frame 1
    var buf2: [32]f32 = @splat(0);
    bed.slot.render(&buf2);
    for (buf2) |v| try t.expectApproxEqAbs(@as(f32, 1.0), v, 1e-5);
}

test "dusk: a foreign engine byte is LEFT ALONE - no sound, ever" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].engine = 9;
    bed.slot.noteOn(70, 0);
    try t.expect(!bed.slot.anyLive());
    var buf: [64]f32 = @splat(0);
    bed.slot.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk: an empty S## renders SILENCE, not a crash" {
    var bed = TestBed{};
    bed.wire(.{}); // no data at all
    bed.slot.noteOn(70, 0);
    try t.expect(!bed.slot.anyLive());
}

test "dusk: a reset drains stale intents BEFORE the event (the s82 law)" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.noteOn(70, 0);
    var buf: [64]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.pushNoteOn(60, 0); // a stale intent from the old world
    bed.slot.reset_request.store(true, .release);
    bed.slot.row(.{ .note = 72 }); // the row dispatch reaches it first
    try t.expect(bed.slot.anyLive());
    var live: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.live()) {
            live += 1;
            try t.expectEqual(@as(u8, 72), i.note); // 60 died with the world
        }
    }
    try t.expectEqual(@as(usize, 1), live);
}

test "dusk: the ins byte is a K## address - bare ins selects, note+ins stamps" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.row(.{ .ins = 3 }); // bare: select K03
    try t.expectEqual(@as(u8, 2), bed.slot.patch_idx);
    bed.slot.row(.{ .note = 70, .ins = 5 });
    try t.expectEqual(@as(u8, 4), bed.slot.patch_idx);
    for (&bed.slot.pool) |*i| {
        if (i.live()) try t.expectEqual(@as(u8, 4), i.patch_idx);
    }
}

test "dusk: the built-in table is band-limited material with a saw at morph 0" {
    var data: [BUILTIN_FRAMES * BUILTIN_FLEN]f32 = undefined;
    fillBuiltin(&data);
    var peak: f32 = 0;
    for (data) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.9 and peak <= 0.951); // normalized
    // frame 0 is a saw: first half rises, no plateau — assert it is not
    // the sine (last frame), which crosses zero exactly twice
    var zx0: usize = 0;
    var zxN: usize = 0;
    const last = data[(BUILTIN_FRAMES - 1) * BUILTIN_FLEN ..][0..BUILTIN_FLEN];
    for (0..BUILTIN_FLEN - 1) |i| {
        if ((data[i] < 0) != (data[i + 1] < 0)) zx0 += 1;
        if ((last[i] < 0) != (last[i + 1] < 0)) zxN += 1;
    }
    try t.expect(zxN <= 2); // the sine end
    try t.expect(zx0 > zxN or zx0 == zxN); // saw has at least as many crossings
    // determinism: a second fill is bit-identical
    var again: [BUILTIN_FRAMES * BUILTIN_FLEN]f32 = undefined;
    fillBuiltin(&again);
    try t.expectEqualSlices(f32, &data, &again);
}

test "dusk: frame count floors and the tail past it is ignored (the Polyend shape)" {
    var data: [20]f32 = @splat(0.25);
    const set = testSet(data[0..20], 8); // 2 whole frames + a 4-sample tail
    try t.expectEqual(@as(u32, 2), set.frames);
    try t.expect(set.ok());
}
