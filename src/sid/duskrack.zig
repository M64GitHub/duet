//! THE DUSK RACK — the frame-memory and bus side of the wavetable synth
//! (block XIV, letter a). `dusk.zig` is the pure core: instances,
//! envelopes, the oscillator. This is the glue that owns what the core
//! may not: the FRAME MEMORY (allocated), the DC blockers, the meters,
//! and the add into the session's stereo bus.
//!
//! WHERE THE FRAMES COME FROM. A K## patch names an S## (or $00, the
//! BUILT-IN morph table), and the audio thread must never read the live
//! sample bank (THE STALE JAM law) — so the rack converts each patch's
//! frames into DUSK-OWNED f32 storage in the DEVICE-STOPPED cycle
//! (`buildSets`), the reSID-FIR precedent: nothing allocates near the
//! audio thread, and a swap can only happen while it is not running.
//! XIV.b: the same road now also builds each set's MIP CHAIN — level 0
//! verbatim, then band-limited halvings (`dusk.buildMips`) — so a high
//! note reads frames that fit under Nyquist and `alias: raw` still has
//! the untouched level 0 to point at.
//!
//! WHERE IT RENDERS. Inside the player's spans, exactly like DUST
//! (`dusk_render_fn` beside `dust_render_fn`), so a note dispatched at a
//! tick boundary is heard from that boundary's sample.
//!
//! THE STRIP (XIV.b+). Each armed slot is a full console strip, the
//! DUST strip's own stages and order — DC blocker, 3-band EQ, fader,
//! then the add into the stereo bus with the four SENDS tapped off the
//! placed signal — with THE ONE STRIP-CHAIN DIFFERENCE §8 rules: a
//! DUSK slot is a STEREO source, so its pot is a BALANCE over that
//! stereo (the far side attenuates, the near side stays at unity,
//! centre touches nothing) where a DUST slot is mono constant-power
//! panned INTO stereo. Every stage is BORN BYPASSED and the bypassed
//! path is literally the letter-a loop, so an undialed room renders
//! sample for sample what it rendered before the strips existed. The
//! knobs ride `dsp.Room.dusk[]`/`dusk_bal[]`/`dusk_send[]` and travel
//! by GENERATION (the SidEngine's contract — no device stop for a
//! fader).
//!
//! XIV.e KEPT B11's PROMISE: `width` can make L differ from R, so the
//! whole interior now runs on the PAIR — the slot renders two planar
//! lanes, and DC / EQ / fader each carry per-side state. On dual-mono
//! content (every one-voice patch) the two sides run the identical
//! arithmetic on identical samples, so each lane IS the old mono
//! lane's bytes — the transparency pin holds without a mode switch.
//!
//! BORN UNARMED. Nothing here allocates per note, renders or arrives
//! until a slot is armed; a session with no slot on is byte-for-byte
//! the session DUET had before the synth existed.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const dusk = @import("dusk.zig");
const dust = @import("dust.zig"); // the shared LFO/DAHDSR shapes + XVIII.d's packing
const sidrig = @import("rig.zig");
const itf = @import("../it/format.zig");
const dsp = @import("../audio/dsp.zig");
const tapm = @import("../audio/tap.zig"); // XVIII THE SCOPE: the probe
const inplace = @import("../inplace.zig"); // XXIX.B2: the rack is built through a pointer

pub const MAX = sidrig.MAX_DUSK;

/// The mixer normalisation — THE FAMILY ALIGNMENT (s105, m64's
/// ruling): all four families land on the SAME level on their probes
/// at ZERO faders, anchored to the IT side's openmpt parity
/// (PCM_MASTER, BATTERY's parity row). 0.196 put --dusk-test at 0.224
/// peak beside s105's `PCM_MASTER` 1.2, where it used to chase one
/// reSID's chip level (0.30 -> dusk-test 0.345, ~4 dB over the IT
/// reference — the gap m64 kept fading away by hand). XIX.c (s117)
/// found that 1.2 was openmpt's sinc ringing, not its level, and took
/// it off every family: 0.196/1.2 = 0.1633 puts --dusk-test at 0.188
/// = -14.5 dBFS, the IT law's 0.1875 (= 0.5 x 48/128, a centred
/// full-volume voice at MV 48). A single voice at -14.5 is HEADROOM,
/// not taste: a full arrangement sums to -6..-2 dBFS, and since XIX
/// the song's own MV is the loudness knob — every family follows it.
const GAIN: f32 = 0.1633;

pub const DuskRack = struct {
    sample_rate: u32,
    /// The session allocator, used ONLY on the device-stopped road
    /// (`buildSets` / `deinit`).
    a: std.mem.Allocator,

    /// The pure per-slot state. The PLAYER points straight at these and
    /// the UI pushes notes into their rings — dust's contract, one
    /// synth over.
    slots: [MAX]dusk.Slot = @splat(.{}),
    /// XIV.e: one blocker per SIDE — the slot is a stereo pair now
    dc: [MAX][2]dusk.DcBlock = @splat(@splat(.{})),
    on: [MAX]bool = @splat(false),
    /// Nothing renders until this is true — the SidEngine's own switch.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// THE FRAME MEMORY. `sets[i]` is what K(i+1) plays; `storage[i]`
    /// is the owned conversion behind it (null = the built-in or an
    /// empty S##). The built-in table is generated once per rack.
    sets: [dusk.PATCHES]dusk.FrameSet = @splat(.{}),
    storage: [dusk.PATCHES]?[]f32 = @splat(null),
    /// ... and what they were built from (XXXV.4): `stale` asks the live bank
    /// against it.
    keys: [dusk.PATCHES]Key = @splat(.{}),
    /// Frames that were replaced while a note was on them: it ends on them,
    /// and they go with the next replacing or build.
    retired: [dusk.PATCHES]?[]f32 = @splat(null),
    builtin: []f32 = &.{},

    /// Per-slot MUTE, bit per slot — composed by the UI (glance + solo)
    /// and by the stem renders (a slot is a stem row of its own since
    /// XIV.b+; the mask itself is older — born with the rack so letter
    /// a's stem sets could silence a synth that had no rows yet). A
    /// muted slot still renders and advances; only the arrival is
    /// dropped, so unmuting is a continuation.
    mute: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    // ---- XIV.b+: THE STRIP ------------------------------------------
    //
    // The room, read by GENERATION at a span boundary (dustrack's copy
    // of the SidEngine contract, one bank over). null = no console
    // wired = the letter-a loop. XIV.f: the AUTO layer joined — the
    // grid's send letters land there (M33: a performance, not an
    // edit) and `loadRoom` folds them over the console's amounts.
    room: ?*const dsp.Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    room_seen: u32 = std.math.maxInt(u32),
    auto: ?*const dsp.fx.Auto = null,
    auto_seen: u32 = std.math.maxInt(u32),
    /// XVIII THE SCOPE's probe — the Engine's own instance (XXI.a).
    probe: ?*tapm.Probe = null,
    fader_on: [MAX]bool = @splat(false),
    fader_tgt: [MAX]f32 = @splat(1.0),
    ramp: [MAX]dsp.GainRamp = @splat(.{}),
    /// XIV.e — ON THE PAIR (B11's promise kept): one Eq3 per side,
    /// both configured from the same knobs; identical sides run
    /// identical arithmetic, which is the transparency pin's proof.
    eq: [MAX][2]dsp.Eq3 = @splat(@splat(.{})),
    bal: [MAX]i8 = @splat(0),
    send_g: [MAX][dsp.fx.N_UNITS]f32 = @splat(@splat(0)),
    sending: [MAX]bool = @splat(false),
    /// The placed stereo contribution, built only for a slot whose send
    /// is dialed — the tap and the mix add read the same samples
    /// (dustrack's `stmp`, one bank over).
    stmp: [dsp.SPAN_FRAMES * 2]f32 = undefined,
    /// The loudest live instance's amp-envelope counter (0-255) — the
    /// strip meter's second bar, `dust.env_pub`'s twin from the
    /// software ladder instead of a reSID.
    env_pub: [MAX]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0)),
    /// XVIII.d THE MOD STRIP, DUSK's own: the four SLOT-scoped LFOs and
    /// the four mod envelopes of the NEWEST sounding note (they are per
    /// INSTANCE here — §8's scope split — so the strip watches the note
    /// you just played, which is the one you are dialing against).
    mod_pub: [MAX]atomic64.Value(u64) = @splat(atomic64.Value(u64).init(0)),
    mod_live_pub: [MAX]std.atomic.Value(u16) = @splat(std.atomic.Value(u16).init(0)),

    /// Per-slot peak of the last span (post-DC, pre-bus) — the grid's
    /// column VU and the coming strip meter. f32 bits; the UI swaps to 0.
    peak_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),

    /// the slot's planar PAIR (XIV.e) — L and R lanes through the strip,
    /// one span at a time (THE SPAN, `dsp.SPAN_FRAMES`, XXIX.B5)
    scratch: [dsp.SPAN_FRAMES]f32 = undefined,
    scratch_r: [dsp.SPAN_FRAMES]f32 = undefined,

    /// Build the rack IN PLACE (XXIX.B2): every field its declared
    /// default through the pointer — never a 200 KB value returned on
    /// the stack (Debug reserved it in `Engine.wireDusk`'s frame on every
    /// build, DUSK or not), never a constant image of the struct — then
    /// the blockers' corner for this rate.
    pub fn init(self: *DuskRack, sample_rate: u32, a: std.mem.Allocator) void {
        inplace.init(self, .{ .sample_rate = sample_rate, .a = a });
        for (&self.dc) |*pair| {
            for (pair) |*d| d.config(sample_rate);
        }
    }

    /// UI thread, BEFORE the device runs: hand the rack the console
    /// (`DustRack.wireRoom`'s twin — same contract, same thread rule).
    pub fn wireRoom(
        self: *DuskRack,
        room: *const dsp.Room,
        gen: *const std.atomic.Value(u32),
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.room_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the layer the GRID's sends
    /// land in (`DustRack.wireAuto`'s twin, same contract).
    pub fn wireAuto(self: *DuskRack, auto: *const dsp.fx.Auto) void {
        self.auto = auto;
        self.auto_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the SCOPE's probe (XVIII) a
    /// slot's stereo pair is pushed into when it is the armed source.
    pub fn wireProbe(self: *DuskRack, probe: *tapm.Probe) void {
        self.probe = probe;
    }

    /// The room changed: copy each slot's strip stages (loadRoom's
    /// shape, span boundary, coefficients recomputed only where a knob
    /// moved).
    fn loadRoom(self: *DuskRack) void {
        const r = self.room orelse return;
        for (0..MAX) |s| {
            const was_on = self.fader_on[s];
            self.fader_on[s] = r.dusk[s].fader.on;
            self.fader_tgt[s] = dsp.dbToLin(r.dusk[s].fader.db);
            if (!was_on and self.fader_on[s]) self.ramp[s].snap(self.fader_tgt[s]);
            // both sides read the same knobs (XIV.e: the pair)
            self.eq[s][0].config(self.sample_rate, &r.dusk[s].eq);
            self.eq[s][1].config(self.sample_rate, &r.dusk[s].eq);
            self.bal[s] = r.dusk_bal[s];
            // XIV.f: the grid's send letters override the console's
            // amounts (the AUTO layer, dustrack's line one bank over)
            self.send_g[s] = dsp.fx.gainsOf(
                dsp.fx.autoDusk(self.auto, s, r.dusk_send[s]),
                &r.fx,
            );
            self.sending[s] = dsp.fx.anyGain(self.send_g[s]);
        }
    }

    /// THE BALANCE LAW (§8's strip-chain difference, in numbers): the
    /// slot is a stereo source, so the pot only ATTENUATES the far side
    /// — cos(|bal|/100 · π/2), unity at centre, silent at the rail —
    /// and the near side never moves. No √2, no boost, no
    /// redistribution: a balance must not make one side louder than
    /// the source played it. Centre returns EXACT unity as an early
    /// out, which is the byte-identity pin against the letter-a
    /// renderer (the `panGains` precedent, one law over).
    fn balGains(self: *const DuskRack, slot: usize) [2]f32 {
        const b8 = self.bal[slot];
        if (b8 == 0) return .{ 1.0, 1.0 };
        const a = @cos(@abs(@as(f32, @floatFromInt(b8))) / 100.0 *
            (std.math.pi / 2.0));
        return if (b8 > 0) .{ a, 1.0 } else .{ 1.0, a };
    }

    /// The built-in morph table, generated on first need (device-stopped
    /// road — it allocates). Deterministic: a pure function of nothing.
    /// XIV.b: its mips ride the same half-band chain as every S##'s —
    /// one code path, and the built-in stays clean at any pitch.
    fn builtinSet(self: *DuskRack) dusk.FrameSet {
        const levels = dusk.mipLevels(dusk.BUILTIN_FLEN);
        if (self.builtin.len == 0) {
            const total = dusk.mipTotalLen(dusk.BUILTIN_FRAMES, dusk.BUILTIN_FLEN, levels);
            self.builtin = self.a.alloc(f32, total) catch return .{};
            dusk.fillBuiltin(self.builtin);
            dusk.buildMips(self.builtin, dusk.BUILTIN_FRAMES, dusk.BUILTIN_FLEN, levels);
        }
        return .{
            .data = self.builtin,
            .frame_len = dusk.BUILTIN_FLEN,
            .frames = dusk.BUILTIN_FRAMES,
            .levels = levels,
        };
    }

    /// What a K##'s frames are made of: nothing (an engine this build does not
    /// know, an absent S##: silence, the face says why), the built-in table, or
    /// a sample's PCM in frames this long.
    pub const Key = struct {
        from: enum { none, builtin, pcm } = .none,
        flen: u32 = 0,
        frames: u32 = 0,
        ch: u8 = 1,
        pcm: []const i16 = &.{},

        fn of(p: *const dusk.Patch, samples: []const itf.Sample) Key {
            if (p.engine != dusk.ENGINE_DUSK_V1) return .{}; // LEFT ALONE
            if (p.sample == 0) return .{ .from = .builtin };
            const si = @as(usize, p.sample - 1);
            if (si >= samples.len) return .{};
            const smp = &samples[si];
            if (smp.data.len == 0 or smp.length == 0) return .{};
            const flen = @as(u32, std.math.clamp(p.frame_len, dusk.FRAME_LEN_MIN, dusk.FRAME_LEN_MAX));
            const frames = smp.length / flen; // floored; the tail is ignored
            if (frames == 0) return .{};
            return .{ .from = .pcm, .flen = flen, .frames = frames, .ch = @max(smp.channels, 1), .pcm = smp.data };
        }
    };

    /// The frames of one key; the memory they stand in, when it is their own.
    fn framesOf(self: *DuskRack, k: *const Key, owned: *?[]f32) dusk.FrameSet {
        owned.* = null;
        switch (k.from) {
            .none => return .{},
            .builtin => return self.builtinSet(),
            .pcm => {},
        }
        // XIV.b: level 0 at the head, the band-limited mips behind it
        const levels = dusk.mipLevels(k.flen);
        const buf = self.a.alloc(f32, dusk.mipTotalLen(k.frames, k.flen, levels)) catch return .{};
        const ch: usize = k.ch;
        for (buf[0 .. @as(usize, k.frames) * k.flen], 0..) |*v, i| {
            // mono-ize on the way in: frames are waveforms, not mixes
            var acc: i32 = 0;
            for (0..ch) |c| acc += k.pcm[i * ch + c];
            v.* = @as(f32, @floatFromInt(acc)) / (32768.0 * @as(f32, @floatFromInt(ch)));
        }
        dusk.buildMips(buf, k.frames, k.flen, levels);
        owned.* = buf;
        return .{ .data = buf, .frame_len = k.flen, .frames = k.frames, .levels = levels };
    }

    /// DEVICE-STOPPED ONLY: rebuild every K##'s frames from the bank
    /// and the IT sample bank. Called wherever the graph is built — the whole
    /// address space every time (the s58 graph-gate law: a gate may only test
    /// facts that cannot change without a rebuild, so there is no gate).
    /// Sounding instances hold copies of the OLD descriptors, which is
    /// why every road here also resets the slots.
    pub fn buildSets(self: *DuskRack, bank: *const [dusk.PATCHES]dusk.Patch, samples: []const itf.Sample) void {
        for (0..dusk.PATCHES) |i| {
            if (self.storage[i]) |s| self.a.free(s);
            if (self.retired[i]) |s| self.a.free(s);
            self.retired[i] = null;
            self.keys[i] = Key.of(&bank[i], samples);
            self.sets[i] = self.framesOf(&self.keys[i], &self.storage[i]);
        }
        // the old descriptors may be freed: no instance survives a rebuild
        for (&self.slots) |*s| s.silence();
    }

    // ------------------------------- the frames under a playing song (XXXV.4)
    //
    // `stale` asks which K## have others now, `make` builds them BESIDE the
    // render (a long sample takes milliseconds), `take` puts them in while
    // nobody renders, which is a handful of words. The bank and the samples are
    // the UI thread's own, so reading them in `make` races with nobody.

    /// The K## whose frames are not the ones the bank asks for, a bit each.
    pub fn stale(self: *const DuskRack, bank: *const [dusk.PATCHES]dusk.Patch, samples: []const itf.Sample) u32 {
        var out: u32 = 0;
        for (bank, &self.keys, 0..) |*p, *k, i| {
            if (!std.meta.eql(k.*, Key.of(p, samples))) out |= @as(u32, 1) << @intCast(i);
        }
        return out;
    }

    pub const Made = struct {
        which: u32 = 0,
        keys: [dusk.PATCHES]Key = undefined,
        sets: [dusk.PATCHES]dusk.FrameSet = undefined,
        storage: [dusk.PATCHES]?[]f32 = undefined,

        /// Not taken after all.
        pub fn deinit(self: *Made, a: std.mem.Allocator) void {
            for (0..dusk.PATCHES) |i| if (self.which >> @intCast(i) & 1 != 0) {
                if (self.storage[i]) |s| a.free(s);
            };
            self.which = 0;
        }
    };

    pub fn make(self: *DuskRack, out: *Made, which: u32, bank: *const [dusk.PATCHES]dusk.Patch, samples: []const itf.Sample) void {
        out.which = which;
        for (0..dusk.PATCHES) |i| if (which >> @intCast(i) & 1 != 0) {
            out.keys[i] = Key.of(&bank[i], samples);
            out.sets[i] = self.framesOf(&out.keys[i], &out.storage[i]);
        };
    }

    /// NOBODY RENDERS: they are the K##s' frames from here on. A note that is
    /// on the old ones ends on them, the way `^^^` ends it.
    pub fn take(self: *DuskRack, m: *Made) void {
        for (&self.retired) |*r| if (r.*) |old| {
            if (self.reads(old)) continue;
            self.a.free(old);
            r.* = null;
        };
        for (0..dusk.PATCHES) |i| if (m.which >> @intCast(i) & 1 != 0) {
            for (&self.slots) |*s| s.cutPatch(@intCast(i));
            if (self.storage[i]) |old| {
                if (self.retired[i]) |older| { // replaced twice in 6 ms: dead stop
                    for (&self.slots) |*s| s.dropFrames(older);
                    self.a.free(older);
                }
                self.retired[i] = old;
            }
            self.storage[i] = m.storage[i];
            self.sets[i] = m.sets[i];
            self.keys[i] = m.keys[i];
        };
        m.which = 0;
    }

    fn reads(self: *const DuskRack, frames: []const f32) bool {
        for (&self.slots) |*s| if (s.readsFrames(frames)) return true;
        return false;
    }

    /// NOBODY RENDERS: two K## changed places, and every note goes with its own.
    pub fn renumber(self: *DuskRack, a: u8, b: u8, cells: bool) void {
        std.mem.swap(Key, &self.keys[a], &self.keys[b]);
        std.mem.swap(dusk.FrameSet, &self.sets[a], &self.sets[b]);
        std.mem.swap(?[]f32, &self.storage[a], &self.storage[b]);
        for (&self.slots) |*s| s.renumber(a, b, cells);
    }

    /// UI thread, device stopped: wire a slot to the LIVE bank and the
    /// rack's frame sets.
    pub fn arm(self: *DuskRack, slot: usize, bank: *const [dusk.PATCHES]dusk.Patch, patch: u8) !void {
        if (slot >= MAX) return error.DuskSlotOutOfRange;
        // IN PLACE (XXIX.B2): a slot is 16,776 bytes on the host, 16,256
        // of them the instance pool — a literal here copied a constant
        // image of the whole slot
        inplace.init(&self.slots[slot], .{
            .bank = bank,
            .sets = &self.sets,
            .patch_idx = @min(patch, dusk.PATCHES - 1),
            .home = @min(patch, dusk.PATCHES - 1),
            .sample_rate = @as(f64, @floatFromInt(@max(self.sample_rate, 1))),
            // fixed per slot, never from a clock: THE DETERMINISM LAW
            .seed = 0x5EED_D05C ^ (@as(u32, @intCast(slot)) *% 0x9E37_79B9),
        });
        for (&self.dc[slot]) |*d| {
            d.config(self.sample_rate);
            d.reset();
        }
        self.on[slot] = true;
    }

    /// ... and park it: the pool goes, the column keeps its bytes.
    pub fn park(self: *DuskRack, slot: usize) void {
        if (slot >= MAX) return;
        self.on[slot] = false;
        inplace.init(&self.slots[slot], .{}); // XXIX.B2: arm's law
        self.peak_pub[slot].store(0, .monotonic);
        self.env_pub[slot].store(0, .monotonic);
        self.mod_pub[slot].store(0, .monotonic);
        self.mod_live_pub[slot].store(0, .monotonic);
        // the strip's own memory goes with the pool: a re-armed slot
        // starts from its knobs, never from the last one's ring
        for (&self.eq[slot]) |*e| e.resetState();
        self.room_seen = std.math.maxInt(u32); // ... and re-reads them
    }

    pub fn deinit(self: *DuskRack) void {
        for (0..MAX) |s| self.park(s);
        for (&self.storage) |*st| {
            if (st.*) |s| self.a.free(s);
            st.* = null;
        }
        for (&self.retired) |*st| {
            if (st.*) |s| self.a.free(s);
            st.* = null;
        }
        if (self.builtin.len > 0) self.a.free(self.builtin);
        self.builtin = &.{};
        self.enabled.store(false, .release);
    }

    pub fn anyOn(self: *const DuskRack) bool {
        for (self.on) |o| {
            if (o) return true;
        }
        return false;
    }

    /// Every armed slot silenced — the transport's stop, the graph's
    /// teardown. UI thread ONLY with the device stopped; the audio
    /// thread's road in is each slot's own `reset_request`.
    pub fn resetAll(self: *DuskRack) void {
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            self.slots[s].silence();
            for (&self.dc[s]) |*d| d.reset();
            // biquad ring state zeroes where its host resets (M17):
            // offline renders start deterministic, nothing rings across
            for (&self.eq[s]) |*e| e.resetState();
        }
    }

    /// XXIII.c THE MIXER FLUSH — the SLOT STRIPS' half, DUST's shape
    /// one bank over: the pair of DC blockers and the pair of 3-bands
    /// each slot's strip carries, flushed at a render span head on the
    /// audio thread (no instance is touched).
    pub fn flushStrips(self: *DuskRack) void {
        for (0..MAX) |s| {
            for (&self.dc[s]) |*d| d.reset();
            for (&self.eq[s]) |*e| e.resetState();
        }
    }

    /// Ask every armed slot to silence itself at the next span head —
    /// the UI-thread-safe half (dust's shape).
    pub fn requestReset(self: *DuskRack) void {
        for (0..MAX) |s| self.slots[s].reset_request.store(true, .release);
    }

    /// THE SLOT SELECTOR IS THE JAM (the DUST law, one bank over): the
    /// UI points the slot at a patch and the audio thread picks it up.
    pub fn selectPatch(self: *DuskRack, slot: usize, patch: u8) void {
        if (slot >= MAX) return;
        self.slots[slot].pushPatch(patch);
    }

    /// Add into an interleaved stereo f32 buffer — the player calls this
    /// once per span. XIV.b+ built the strip; XIV.e moved its interior
    /// ONTO THE PAIR (B11's promise: `width` can make L differ from R):
    /// the slot renders two planar lanes, then DC, EQ and fader run per
    /// side — identical arithmetic per side, so dual-mono content (every
    /// one-voice patch) still renders the letter-a loop's bytes — then
    /// the balance gains at the add, with the placed stereo tapped into
    /// the send buses when a send is dialed. This is the rack at THE
    /// DEFAULT SONG LEVEL (XIX) — `--dusk-test`, the unit tests; the
    /// player's hook calls `renderAt` with the song's own.
    pub fn render(self: *DuskRack, out: []f32, taps: dsp.fx.Taps) void {
        self.renderAt(out, taps, 1.0);
    }

    /// ... at `level`, THE SONG LEVEL (XIX): IT's GV x MV, handed in per
    /// span by `Player.songLevel` and folded into GAIN at the source,
    /// where the strip stages already read the level the bus will.
    /// 1.0 to the bit.
    pub fn renderAt(self: *DuskRack, out: []f32, taps: dsp.fx.Taps, level: f32) void {
        if (!self.enabled.load(.acquire)) return;
        const total = out.len / 2;
        if (total == 0) return;
        // the console's knobs travel by generation (M17's contract),
        // read once per call = at a span boundary = sample-accurate;
        // XIV.f: a grid send bumps the AUTO generation the same way
        if (self.room_gen) |rg| {
            const rgen = rg.load(.acquire);
            const agen = if (self.auto) |a| a.gen.load(.acquire) else self.auto_seen;
            if (rgen != self.room_seen or agen != self.auto_seen) {
                self.room_seen = rgen;
                self.auto_seen = agen;
                self.loadRoom();
            }
        }
        const mute_mask = self.mute.load(.acquire);
        // XVIII — the SCOPE's armed source, read once at the span head
        const pcode: u32 = if (self.probe) |pr| pr.armed() else 0;
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            self.slots[s].drain(); // the keyboard's notes, at the span head
            const muted = (mute_mask >> @intCast(s)) & 1 == 1;
            const g = self.balGains(s);
            const centred = g[0] == 1.0 and g[1] == 1.0;
            const tap_on = taps.any and self.sending[s] and !muted;
            const probing = tapm.codeIs(pcode, .dusk_slot, s);
            var done: usize = 0;
            var peak: f32 = 0;
            while (done < total) {
                const n: usize = @min(total - done, @as(usize, self.scratch.len));
                const fl = self.scratch[0..n];
                const fr = self.scratch_r[0..n];
                @memset(fl, 0);
                @memset(fr, 0);
                self.slots[s].render(fl, fr);
                self.dc[s][0].process(fl);
                self.dc[s][1].process(fr);
                // the mixer normalisation, in place — the strip stages
                // below see the level the bus will (and the song's, XIX)
                const norm = GAIN * level;
                for (fl) |*v| v.* *= norm;
                for (fr) |*v| v.* *= norm;
                // THE STRIP on the pair: EQ per side (same knobs, own
                // state), then the fader ramped per FRAME — one ramp,
                // both lanes, or a dialed fader would tilt the image.
                // Every stage is born bypassed and does not touch a
                // sample while it is.
                if (self.eq[s][0].on) {
                    self.eq[s][0].processMono(fl);
                    self.eq[s][1].processMono(fr);
                }
                if (self.fader_on[s]) {
                    const tgt = self.fader_tgt[s];
                    const ramp_frames: f32 =
                        @floatFromInt(@max(self.sample_rate / 1000, 1));
                    const d = (tgt - self.ramp[s].cur) / ramp_frames;
                    var fg = self.ramp[s].cur;
                    for (fl, fr) |*vl, *vr| {
                        if (fg != tgt) {
                            fg += d;
                            if ((d > 0 and fg > tgt) or (d < 0 and fg < tgt)) fg = tgt;
                        }
                        vl.* *= fg;
                        vr.* *= fg;
                    }
                    self.ramp[s].cur = fg;
                }
                // the meter is post-fader PRE-BALANCE: the strip you
                // hear (the DUST strip's own rule, pre-pan there) —
                // the pair's louder side
                for (fl, fr) |vl, vr| peak = @max(peak, @max(@abs(vl), @abs(vr)));
                // ... and THE PROBE (XVIII) takes the pair itself from
                // the same point, both sides: DUSK is the one family
                // whose source is genuinely stereo, so the scope keeps
                // the two lanes instead of folding them here.
                if (probing) if (self.probe) |pr| pr.ring.pushPair(fl, fr);
                const span = out[(done + 0) * 2 .. (done + n) * 2];
                if (!muted) {
                    if (centred) {
                        // the letter-a loop, sample for sample
                        for (fl, fr, 0..) |vl, vr, i| {
                            span[i * 2] += vl;
                            span[i * 2 + 1] += vr;
                        }
                    } else {
                        for (fl, fr, 0..) |vl, vr, i| {
                            span[i * 2] += vl * g[0];
                            span[i * 2 + 1] += vr * g[1];
                        }
                    }
                }
                if (tap_on) {
                    // the placed stereo contribution, so the tap and the
                    // mix add read the same samples
                    const st = self.stmp[0 .. n * 2];
                    for (fl, fr, 0..) |vl, vr, i| {
                        st[i * 2] = vl * g[0];
                        st[i * 2 + 1] = vr * g[1];
                    }
                    taps.sub(done, n).addStrip(st, self.send_g[s]);
                }
                done += n;
            }
            const prev: f32 = @bitCast(self.peak_pub[s].load(.monotonic));
            self.peak_pub[s].store(@bitCast(@max(peak, prev)), .monotonic);
            self.env_pub[s].store(self.slots[s].envPeak(), .monotonic);
            self.publishModStrip(s);
        }
    }

    /// XVIII.d: the slot's live modulation, for the scope's strip.
    fn publishModStrip(self: *DuskRack, s: usize) void {
        const sl = &self.slots[s];
        const envs: []const dust.EnvRun = if (sl.newestModEnvs()) |envs2|
            envs2
        else
            &[_]dust.EnvRun{};
        self.mod_pub[s].store(dust.packModStrip(&sl.lfo, envs), .monotonic);
        var live: u16 = 0;
        if (sl.patch()) |p| {
            for (p.lfos, 0..) |l, i| {
                if (l.on()) live |= @as(u16, 1) << @intCast(i);
            }
            for (p.mod_envs, 0..) |e, i| {
                if (e.on()) live |= @as(u16, 1) << @intCast(dust.MOD_STRIP_LFOS + i);
            }
        }
        self.mod_live_pub[s].store(live, .monotonic);
    }

    /// The render hook the player calls inside its spans.
    pub fn renderFn(ctx: *anyopaque, out: []f32, taps: dsp.fx.Taps, level: f32) void {
        const self: *DuskRack = @ptrCast(@alignCast(ctx));
        self.renderAt(out, taps, level);
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "XXIX.B2: the DUSK rack built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig): different garbage under each copy, one
    // built through the pointer, one by the literal plus the blockers'
    // corner — the way `init` returned it BY VALUE until XXIX.B2.
    const a = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(a);
    const b = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    a.init(44100, t.allocator);
    b.* = .{ .sample_rate = 44100, .a = t.allocator };
    for (&b.dc) |*pair| {
        for (pair) |*d| d.config(44100);
    }
    try inplace.expectSame(DuskRack, a, b);
}

test "XXIX.B2: arm and park build the DUSK slot in place, field for field the literals they replaced" {
    // THE PIN for `dusk.Slot` (16 KB) on its own: `arm`'s in-place
    // build against the five-field literal it replaced, garbage under
    // both; then `park`'s against `.{}`
    // (48 kHz, not the slot's own 44,100 default: a dropped
    // `.sample_rate` must read as a difference)
    const r = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(r);
    r.init(48000, t.allocator);
    defer r.deinit();
    var bank: [dusk.PATCHES]dusk.Patch = @splat(dusk.defaultPatch());
    const want = try t.allocator.create(dusk.Slot);
    defer t.allocator.destroy(want);
    @memset(std.mem.asBytes(&r.slots[2]), 0x5A);
    @memset(std.mem.asBytes(want), 0xA5);
    try r.arm(2, &bank, 7);
    want.* = .{
        .bank = &bank,
        .sets = &r.sets,
        .patch_idx = 7,
        .home = 7,
        .sample_rate = 48000,
        .seed = 0x5EED_D05C ^ (@as(u32, 2) *% 0x9E37_79B9),
    };
    try inplace.expectSame(dusk.Slot, &r.slots[2], want);
    @memset(std.mem.asBytes(&r.slots[2]), 0x5A);
    r.park(2);
    want.* = .{};
    try inplace.expectSame(dusk.Slot, &r.slots[2], want);
}

test "duskrack: buildSets converts an S## (mono-ized, floored, tail dropped)" {
    const rack = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(rack);
    rack.init(44100, t.allocator);
    defer rack.deinit();
    var bank: [dusk.PATCHES]dusk.Patch = @splat(dusk.defaultPatch());
    bank[0].sample = 1;
    bank[0].frame_len = 8;
    // a stereo S01: 20 frames = 2 whole 8-sample frames + a 4-frame tail
    var pcm: [40]i16 = undefined;
    for (0..20) |i| {
        pcm[i * 2] = 16384; // L
        pcm[i * 2 + 1] = -16384; // R — mono-izes to exactly zero
    }
    var samples = [_]itf.Sample{.{
        .length = 20,
        .channels = 2,
        .data = &pcm,
    }};
    rack.buildSets(&bank, &samples);
    const set = &rack.sets[0];
    try t.expect(set.ok());
    try t.expectEqual(@as(u32, 8), set.frame_len);
    try t.expectEqual(@as(u32, 2), set.frames); // floored, the tail dropped
    for (set.data) |v| try t.expectEqual(@as(f32, 0), v); // L+R averaged

    // K02 stays on the BUILT-IN (sample $00): the saw-solo law's floor —
    // and XIV.b gives it the full mip chain (512 halves to 16)
    try t.expect(rack.sets[1].ok());
    try t.expectEqual(@as(u32, dusk.BUILTIN_FLEN), rack.sets[1].frame_len);
    try t.expectEqual(dusk.mipLevels(dusk.BUILTIN_FLEN), rack.sets[1].levels);
    try t.expectEqual(
        dusk.mipTotalLen(dusk.BUILTIN_FRAMES, dusk.BUILTIN_FLEN, rack.sets[1].levels),
        rack.builtin.len,
    );
    // an 8-sample frame is under the mip floor: level 0 only, unchanged
    try t.expectEqual(@as(u8, 1), rack.sets[0].levels);

    // an S## the bank does not have renders SILENCE, not a crash
    bank[2].sample = 9;
    rack.buildSets(&bank, &samples);
    try t.expect(!rack.sets[2].ok());
}

test "duskrack: the strip is born bypassed (virgin room = the unwired loop)" {
    var bank: [dusk.PATCHES]dusk.Patch = @splat(dusk.defaultPatch());
    const a = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(a);
    a.init(44100, t.allocator);
    defer a.deinit();
    a.buildSets(&bank, &.{});
    try a.arm(0, &bank, 0);
    a.enabled.store(true, .release);
    a.slots[0].noteOn(70, 0);
    var out_a: [512 * 2]f32 = @splat(0);
    a.render(&out_a, .{});

    const b = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(b);
    b.init(44100, t.allocator);
    defer b.deinit();
    var room = dsp.Room{};
    var gen = std.atomic.Value(u32).init(1);
    b.wireRoom(&room, &gen);
    b.buildSets(&bank, &.{});
    try b.arm(0, &bank, 0);
    b.enabled.store(true, .release);
    b.slots[0].noteOn(70, 0);
    var out_b: [512 * 2]f32 = @splat(0);
    b.render(&out_b, .{});

    // an undialed console must not move a sample (the transparency pin)
    try t.expectEqualSlices(f32, &out_a, &out_b);
    try t.expect(out_b[100] != 0); // ... and the note is actually there
    try t.expectEqual(out_b[100], out_b[101]); // dual-mono until XIV.e

    // THE BALANCE LAW: +100 silences the LEFT side and leaves the
    // right EXACTLY the centred value — attenuate-only, never a boost
    room.dusk_bal[0] = 100;
    _ = gen.fetchAdd(1, .release);
    const c = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(c);
    c.init(44100, t.allocator);
    defer c.deinit();
    c.wireRoom(&room, &gen);
    c.buildSets(&bank, &.{});
    try c.arm(0, &bank, 0);
    c.enabled.store(true, .release);
    c.slots[0].noteOn(70, 0);
    var out_c: [512 * 2]f32 = @splat(0);
    c.render(&out_c, .{});
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        try t.expect(@abs(out_c[i * 2]) < 1e-6); // far side dead
        try t.expectEqual(out_b[i * 2 + 1], out_c[i * 2 + 1]); // near side untouched
    }

    // ... and the meter's second bar reads the software ladder
    try t.expect(c.env_pub[0].load(.monotonic) > 0);
}

test "duskrack: a rebuild resets the pools (no instance survives a set swap)" {
    const rack = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(rack);
    rack.init(44100, t.allocator);
    defer rack.deinit();
    var bank: [dusk.PATCHES]dusk.Patch = @splat(dusk.defaultPatch());
    rack.buildSets(&bank, &.{});
    try rack.arm(0, &bank, 0);
    rack.enabled.store(true, .release);
    rack.slots[0].noteOn(70, 0);
    try t.expect(rack.slots[0].anyLive());
    rack.buildSets(&bank, &.{}); // the stopped road's swap
    try t.expect(!rack.slots[0].anyLive());
}

test "duskrack: XIV.e - width reaches the BUS as real stereo, through the strip" {
    var bank: [dusk.PATCHES]dusk.Patch = @splat(dusk.defaultPatch());
    bank[0].voices = 2;
    bank[0].detune = .{ 0, 9, 0, 0, 0, 0, 0, 0 };
    bank[0].phase = .aligned;
    bank[0].width = dusk.WIDTH_MAX;
    const rack = try t.allocator.create(DuskRack);
    defer t.allocator.destroy(rack);
    rack.init(44100, t.allocator);
    defer rack.deinit();
    // the strip fully dialed: EQ + fader run ON THE PAIR (B11 kept)
    var room = dsp.Room{};
    room.dusk[0].fader = .{ .on = true, .db = -3.0 };
    room.dusk[0].eq = .{ .on = true, .lo_db = 2.0, .mid_db = 0, .hi_db = -2.0 };
    var gen = std.atomic.Value(u32).init(1);
    rack.wireRoom(&room, &gen);
    rack.buildSets(&bank, &.{});
    try rack.arm(0, &bank, 0);
    rack.enabled.store(true, .release);
    rack.slots[0].noteOn(70, 0);
    var out: [512 * 2]f32 = @splat(0);
    rack.render(&out, .{});
    var differ = false;
    var any: f32 = 0;
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        any = @max(any, @abs(out[i * 2]));
        if (out[i * 2] != out[i * 2 + 1]) differ = true;
    }
    try t.expect(any > 0.001); // it sounds, through EQ + fader
    try t.expect(differ); // and L is NOT R - the pair is real
}
