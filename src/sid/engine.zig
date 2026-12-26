//! SID engine — reSID instances + the multispeed frame-lane scheduler.
//!
//! This is the infrastructure the whole project is named for: register
//! writes land on a sample-accurate timeline, sliced at frame-lane
//! boundaries (1x/2x/4x — 50/100/200 Hz — or any rate). Runs on the audio
//! thread next to the IT player; both add into the same stereo bus.
//!
//! Two clocks drive it: lanes at absolute Hz through a frame callback
//! (the jam, a stand-alone SID-Wizard song, --sid-test), and — in a
//! session with an IT song — the player's own tick spans, which render
//! the engine from inside `Player.mixSpan` so a SID column's write lands
//! on the tick's first sample.

const std = @import("std");
const c = @cImport(@cInclude("sid_shim.h"));

/// THE SID BACKEND SEAM (XXI.c, DESIGN-LIBDUET § 4.2). What the engine
/// asks of a chip emulator, named ONCE: a chip, its model and sampling
/// (set and read back), register writes and reads, clocked samples,
/// the live envelopes — the functions of `sid_shim.h`. reSID 0.16
/// behind that shim is the one implementation; a second (a permissive
/// core for a target that cannot carry GPL, a wasm build without
/// libc++) would be another struct with these names and NOTHING else
/// in the tree changes. No second one is built in block XXI — the seam
/// is here so the license conversation of § 2.1 has a place to land.
pub const SidBackend = ReSid;

/// reSID 0.16 through sid_shim.cpp — the tree's only reSID @cImport.
const ReSid = struct {
    pub const Chip = c.SmSid;

    pub fn create() ?*Chip {
        return c.sm_sid_create();
    }
    pub fn destroy(p: *Chip) void {
        c.sm_sid_destroy(p);
    }
    pub fn reset(p: *Chip) void {
        c.sm_sid_reset(p);
    }
    /// model: 0 = MOS6581, 1 = MOS8580 (the shim's own spelling)
    pub fn setModel(p: *Chip, model: c_int) void {
        c.sm_sid_set_model(p, model);
    }
    /// method: 0 fast, 1 interpolate, 2 resample, 3 resample-fast.
    /// 0 on success — reSID refuses some rate/method combinations.
    pub fn setSampling(p: *Chip, clock_hz: f64, method: c_int, sample_rate: c_int) c_int {
        return c.sm_sid_set_sampling(p, clock_hz, method, sample_rate);
    }
    pub fn getModel(p: *const Chip) c_int {
        return c.sm_sid_get_model(p);
    }
    pub fn getSampling(p: *const Chip) c_int {
        return c.sm_sid_get_sampling(p);
    }
    pub fn write(p: *Chip, addr: u8, value: u8) void {
        c.sm_sid_write(p, addr, value);
    }
    pub fn read(p: *Chip, addr: u8) u8 {
        return c.sm_sid_read(p, addr);
    }
    /// Clock for up to `cycles_inout.*` cycles into at most `buflen`
    /// mono i16 samples; returns samples written, the cycles NOT
    /// consumed left in `cycles_inout`.
    pub fn clock(p: *Chip, cycles_inout: *c_int, buf: [*]i16, buflen: c_int) c_int {
        return c.sm_sid_clock(p, cycles_inout, buf, buflen);
    }
    /// Right after a write that raised voice `v`'s gate (sid_shim.h).
    pub fn full(p: *Chip, v: c_int) void {
        c.sm_sid_full(p, v);
    }
    /// The three voices' envelope counters (0-255), read on the
    /// clocking thread.
    pub fn env(p: *Chip, out3: *[3]u8) void {
        c.sm_sid_env(p, out3);
    }
};
const dsp = @import("../audio/dsp.zig");
// THE CHIPS' DC BLOCKER (s147, XXV.k/4) borrows DUST's, which has done
// this job per slot since XIII: one unit, one cutoff, one set of
// numbers to reason about. dust.zig is the PURE core (std + atomic +
// rig, no reSID, no dsp), so this import adds no cycle and no weight.
const dust = @import("dust.zig");
const inplace = @import("../inplace.zig"); // XXIX.B2: the engine is built through a pointer
const tapm = @import("../audio/tap.zig"); // XVIII THE SCOPE: the probe // THE ROOM (M17) — per-chip faders

pub const PAL_CLOCK: f64 = 985248.0;

pub const Model = enum(c_int) { mos6581 = 0, mos8580 = 1 };
pub const Sampling = enum(c_int) { fast = 0, interpolate = 1, resample = 2, resample_fast = 3 };

pub const Sid = struct {
    ptr: *SidBackend.Chip,
    /// PAL cycles per output sample, as a float — the BUDGET's unit only
    /// (s135): the fraction of a sample between two calls is reSID's own
    /// (`sample_offset`, fixed point), this side carries no accumulator.
    cycles_per_sample: f64,

    pub fn init(model: Model, sampling: Sampling, sample_rate: u32) !Sid {
        const p = SidBackend.create() orelse return error.SidCreate;
        SidBackend.setModel(p, @intFromEnum(model));
        if (SidBackend.setSampling(p, PAL_CLOCK, @intFromEnum(sampling), @intCast(sample_rate)) != 0) {
            SidBackend.destroy(p);
            return error.SidSampling;
        }
        SidBackend.reset(p);
        return .{
            .ptr = p,
            .cycles_per_sample = PAL_CLOCK / @as(f64, @floatFromInt(sample_rate)),
        };
    }

    pub fn deinit(self: *Sid) void {
        SidBackend.destroy(self.ptr);
    }

    pub fn reset(self: *Sid) void {
        SidBackend.reset(self.ptr);
    }

    /// Swap the chip model in place (reSID rebinds wave/filter tables;
    /// register + envelope state carries over).
    ///
    /// XV — SAFE FROM THE AUDIO THREAD, and measured: reSID's
    /// `set_chip_model` (vendor/resid/sid.cc:58) only rebinds static
    /// table pointers, sets mixer_DC and recomputes w0/Q. No allocation,
    /// no state reset, no lock — it times BELOW this machine's timer
    /// resolution. So the racks apply it at a render span head, where
    /// every register write already lands, and a held note simply
    /// carries on in the new chip's voice.
    pub fn setModel(self: *Sid, model: Model) void {
        SidBackend.setModel(self.ptr, @intFromEnum(model));
    }

    /// What this chip is CURRENTLY on (XV's proof — the shim remembers,
    /// reSID does not). The UI never needs these; the tests do. Named
    /// `cur*` because `model`/`sampling` are what the SETTERS call their
    /// arguments, and a getter that shadows them reads worse than both.
    pub fn curModel(self: *const Sid) Model {
        return if (SidBackend.getModel(self.ptr) == 1) .mos8580 else .mos6581;
    }

    pub fn curSampling(self: *const Sid) Sampling {
        return switch (SidBackend.getSampling(self.ptr)) {
            0 => .fast,
            2 => .resample,
            3 => .resample_fast,
            else => .interpolate,
        };
    }

    /// Swap the SAMPLING METHOD in place (s64). Like setModel this keeps
    /// every register, envelope and oscillator where it was — reSID only
    /// rebuilds its resampling tables — so the switch can be flicked
    /// mid-note and the note carries on.
    ///
    /// ALLOCATES (the FIR table), so the audio thread may never be
    /// inside this chip while it runs. XV: that no longer means stopping
    /// the DEVICE — it means the rack `hush`, which costs ~10 ms of
    /// silent chips instead of ~125 ms of silent everything. Measured:
    /// 0.344 ms at RESAMPLE, ~0 at FAST/INTERP (reSID returns early and
    /// only frees). Returns false if reSID refuses the combination —
    /// and then NOTHING changed, mirror included.
    pub fn setSampling(self: *Sid, sampling: Sampling, sample_rate: u32) bool {
        return SidBackend.setSampling(
            self.ptr,
            PAL_CLOCK,
            @intFromEnum(sampling),
            @intCast(sample_rate),
        ) == 0;
    }

    pub fn write(self: *Sid, addr: u8, value: u8) void {
        SidBackend.write(self.ptr, addr, value);
    }

    /// Voice `v`'s gate has just been written up: if its envelope already
    /// stands at full, go on to the decay instead of wrapping to silence
    /// (sid_shim.h). DUST's notes ask for it, nothing else does.
    pub fn full(self: *Sid, v: u8) void {
        SidBackend.full(self.ptr, v);
    }

    /// The chip's live per-voice envelope counters (0-255) — real ADSR
    /// levels for the visualizer's VU bars, not an approximation.
    pub fn env(self: *Sid, out3: *[3]u8) void {
        SidBackend.env(self.ptr, out3);
    }

    /// Render exactly out.len mono samples — and leave the chip STANDING
    /// ON THE LAST SAMPLE'S INSTANT, whatever the call sizes were (s135,
    /// THE CHIP CLOCK SLACK). reSID's `clock(delta_t, buf, n)` has two
    /// exits, tested in this order at the top of every turn: "the budget
    /// will not reach the next sample" — which clocks the chip AHEAD by
    /// the leftover and pre-compensates `sample_offset` — and then "the
    /// buffer is full", which returns with the leftover untouched. The
    /// audio grid survives the first road; a register write after it
    /// does not: it lands late by the leftover, 0..20 cycles decided by
    /// the sequence of call sizes (s131's measurement: RMS 0.061 between
    /// 100-frame and tick-aligned buffers, the same waveform shifted
    /// ~0.4 sample). So the budget is a MARGIN reSID never consumes: two
    /// samples more than the buffer holds. It fills the buffer, hands the
    /// rest back, and the rest is thrown away — the fraction of a sample
    /// between two calls is reSID's own fixed-point `sample_offset`, and
    /// an f64 accumulator beside it would DRIFT against that fixed point
    /// (~1e-6 cycle a sample: a 64-cycle margin over an accumulator is
    /// eaten in ~23 minutes and the ahead-clocking comes back once — the
    /// scratch harness of s135 measured it). Chunk-exact at any size
    /// (the graph pin "THE CHUNK LAW at a chip"), live == --render.
    pub fn render(self: *Sid, out: []i16) void {
        var written: usize = 0;
        while (written < out.len) {
            const need = out.len - written;
            var cyc: c_int = @intFromFloat(@ceil(@as(f64, @floatFromInt(need + 2)) * self.cycles_per_sample));
            const before = cyc;
            const m = SidBackend.clock(self.ptr, &cyc, out[written..].ptr, @intCast(need));
            written += @intCast(m);
            if (m == 0 and cyc == before) {
                @memset(out[written..], 0); // safety: no progress
                return;
            }
        }
    }
};

pub const MAX_SIDS = 4;
pub const MAX_LANES = 4;

/// Constant-power pan normaliser: cos/sin peak at 1/sqrt2 at centre, so
/// scaling by sqrt2 makes pan 0 unity — a centred chip is bit-identical
/// to the pre-pan mixer.
const SQRT2: f32 = std.math.sqrt2;

/// Called at a lane's frame boundary — write registers here; they land
/// sample-accurately at the boundary.
pub const FrameFn = *const fn (ctx: *anyopaque, engine: *SidEngine, lane: usize) void;

pub const Lane = struct {
    samples_per_frame: f64 = 0,
    countdown: f64 = 0,
    active: bool = false,
};

pub const SidEngine = struct {
    sample_rate: u32,
    sids: [MAX_SIDS]?Sid = @splat(null),
    lanes: [MAX_LANES]Lane = @splat(.{}),
    frame_fn: ?FrameFn = null,
    frame_ctx: ?*anyopaque = null,
    /// XXI.d — THE OUTPUT CLOCK for a lane-driven transport (the
    /// standalone SWM): the Engine sets `clock_base` to its frame count
    /// before `render`, and `clock` is the absolute output frame of
    /// the lane boundary a `frame_fn` is being fired at — what the
    /// event ring stamps an SW row with on that road.
    clock_base: u64 = 0,
    clock: u64 = 0,
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XV THE LIVE KNOBS — THE RACK-SILENCE HANDSHAKE. The one knob that
    /// cannot land on the audio thread is SAMPLING QUALITY: reSID
    /// rebuilds its FIR tables there and that ALLOCATES (0.344 ms per
    /// chip, measured, and the only allocating knob we have). So the UI
    /// thread raises this, waits for the audio thread to leave the rack,
    /// re-samples every chip, and drops it again — a ~10 ms hole in the
    /// CHIPS instead of the ~125 ms hole in EVERYTHING that a miniaudio
    /// device teardown used to cost. `hushedResample` in main.zig owns the
    /// protocol; this flag is its whole audio-thread half.
    hush: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// THE STOP'S SILENCE (s136e). A stopped player leaves the last
    /// register state on the chip — a held gate sustains its oscillator
    /// forever. The transport sets this (`Engine.stop`/`rewind`); the
    /// next `renderAt` clears waveform+gate on every voice of EVERY chip
    /// at its head, before any lane fires — span-aligned, on whichever
    /// road renders the chips: standalone, hybrid, co-play. Whoever
    /// plays next re-writes control from its own state, so nothing
    /// desyncs. It lived in SidRig and was consumed on the JAM lane's
    /// frame only: the tracker always arms the keyboard (and F8 stops
    /// the device besides), but a PLAYER never does, has no jam lane,
    /// and m64's web player held a SID tone after STOP forever.
    silence_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XV — the model each chip SHOULD be on, as `@intFromEnum(Model)`.
    /// The UI thread stores; the audio thread applies at the next span
    /// head. Free and allocation-free (see Sid.setModel), so unlike
    /// quality this needs no handshake at all: the switch is heard
    /// mid-note, which is what an A/B wants.
    model_want: [MAX_SIDS]std.atomic.Value(u8) =
        @splat(std.atomic.Value(u8).init(0)),
    /// ... and what each chip IS on. AUDIO THREAD ONLY. null = never
    /// applied, so the first render after a chip appears always lands
    /// the want, whatever `Sid.init` happened to build it with.
    model_have: [MAX_SIDS]?Model = @splat(null),
    /// THE FAMILY ALIGNMENT (s105, m64's ruling; duskrack.zig's GAIN
    /// tells the whole law): the chips' probe lands where the IT side's
    /// does. 0.55 before s105 — chip level, ~6 dB over the IT reference
    /// at zero faders; 0.27 put --sid-test at 0.224 beside s105's
    /// `PCM_MASTER` 1.2; XIX.c (s117) took that 1.2 off every family —
    /// 0.27/1.2 = 0.225 puts --sid-test at 0.186 peak = -14.6 dBFS, the
    /// IT law's 0.1875 at MV 48 within 0.05 dB. The song's MV (XIX)
    /// scales it from here, like everything else.
    gain: f32 = 0.225,
    /// Per-chip stereo placement, -100 (hard left) .. +100 (hard right).
    /// Atomic since M17: the mixer's pan pot edits it LIVE (a single
    /// byte, read once per span — no device stop for a knob).
    pan: [MAX_SIDS]std.atomic.Value(i8) = @splat(std.atomic.Value(i8).init(0)),
    /// THE SPAN's buffers (`tmp`, `ftmp`, `stmp`): one chip's span at a
    /// time, `dsp.SPAN_FRAMES` frames (a compile-time size since XXIX.B5;
    /// the render below slices at it and at the lanes).
    tmp: [dsp.SPAN_FRAMES]i16 = undefined,
    /// Per-CHIP, per-voice envelope counters, published after each render
    /// for the UI's VU bars (audio thread writes, UI reads). Was SID 0
    /// only — with a rig of up to four chips that left chips 2-4 reading
    /// as silent no matter how loud they played.
    env_pub: [MAX_SIDS][3]std.atomic.Value(u8) =
        @splat(@splat(std.atomic.Value(u8).init(0))),
    /// THE ROOM (M17): per-chip faders, read by generation like the
    /// player's channel setup. null = no mixer wired = the pre-mixer
    /// render loop, byte for byte. Wired before the device runs.
    room: ?*const dsp.Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    room_seen: u32 = std.math.maxInt(u32),
    /// THE AUTOMATION LAYER (M33), read-only here: the sends the grid
    /// wrote, folded over the room's own amounts. Its generation is
    /// checked beside the room's — same span boundary, same one
    /// compare.
    auto: ?*const dsp.fx.Auto = null,
    auto_seen: u32 = std.math.maxInt(u32),
    /// XVIII THE SCOPE's probe — the Engine's own instance (XXI.a).
    /// Wired before the device runs; null = nothing pushes.
    probe: ?*tapm.Probe = null,
    chip_on: [MAX_SIDS]bool = @splat(false),
    chip_tgt: [MAX_SIDS]f32 = @splat(1.0),
    chip_ramp: [MAX_SIDS]dsp.GainRamp = @splat(.{}),
    /// Per-chip 3-band EQ (I.3c) — MONO, between the chip's render and
    /// the pan-add: the chip is a mono source placed in the room, so
    /// EQ before pan is half the cost and the honest model (M17).
    chip_eq: [MAX_SIDS]dsp.Eq3 = @splat(.{}),
    /// PER-CHIP DC BLOCKER (XXV.k/4 — internal_docs/BACKLOG.md's top
    /// shelf since s138). reSID's own external filter high-passes at
    /// ~16.7 Hz, but it steps that filter in INTEGERS
    /// (`w0hp*delta_t*(Vlp - Vhp) >> 20`, vendor/resid/extfilt.cc), so
    /// under about 10000 of a 734400 full scale the step TRUNCATES TO
    /// ZERO and the offset the stage exists to remove sticks. It is
    /// not a stop artifact: it rides every render, eats that much
    /// headroom, and pours a DC into any send the strip feeds — a
    /// delay hands it back one delay time later as a soft tick.
    /// DUST's `DcBlock` at DUST's own 5 Hz, one per chip.
    chip_dc: [MAX_SIDS]dust.DcBlock = @splat(.{}),
    /// f32 twin of `tmp` for the EQ path (the biquads run on floats;
    /// the bypassed loops keep converting inline, untouched).
    ftmp: [dsp.SPAN_FRAMES]f32 = undefined,
    /// THE SENDS (M32): a chip that feeds an FX bus renders through
    /// `stmp` — its own stereo contribution, placed in the room — so
    /// the tap and the mix add read the same samples. Zeroed sends
    /// never reach this path: the three loops below stay the old code.
    stmp: [dsp.SPAN_FRAMES * 2]f32 = undefined,
    chip_send: [MAX_SIDS][dsp.fx.N_UNITS]f32 = @splat(@splat(0)),
    chip_sending: [MAX_SIDS]bool = @splat(false),
    /// Per-chip strip meter: peak |sample| of the chip's last span,
    /// post-fader pre-pan (the strip you hear, mono — the chip is a
    /// mono source in the room), f32 bits. Pure reads; UI decays.
    chip_peak_pub: [MAX_SIDS]std.atomic.Value(u32) =
        @splat(std.atomic.Value(u32).init(0)),
    /// THE GATE MASK (M17): bit chip*3+voice suppresses that voice at
    /// the register funnel — the UI composes it (saved chan_pan bit 7
    /// of channels 52..63 + strip glances + solo) and stores; write()
    /// forces the GATE bit to 0 on masked control writes while
    /// everything else flows, so the oscillator keeps running and a
    /// ring-mod/sync NEIGHBOUR keeps its source (SID-Wizard's own
    /// principle — the mute cannot change the other voices' sound).
    /// Every drive source funnels through write(): SD columns, SWM
    /// co-play, hybrid, the lanes — one mask covers all of them.
    gate_mask: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    /// audio-side copy, updated at render start (span boundary =
    /// sample-accurate); a mask RISE forces the shadowed control byte
    /// through with GATE cleared so a sustained note closes instead of
    /// ringing forever — a fall does nothing, the next gate-on passes
    gate_applied: u16 = 0,
    /// last control byte written per chip:voice (waveform/sync/ring
    /// bits ride along on the forced gate-off)
    ctrl_shadow: [MAX_SIDS][3]u8 = @splat(@splat(0)),

    /// Build the engine IN PLACE (XXIX.B2): 57 KB of scratch and state
    /// through the pointer, every field its declared default — the
    /// Engine holds it BY VALUE, so a returned value was a stack
    /// temporary of its size on every `Engine.create`.
    pub fn init(self: *SidEngine, sample_rate: u32) void {
        inplace.init(self, .{ .sample_rate = sample_rate });
        for (&self.chip_dc) |*d| d.config(sample_rate);
    }

    /// UI thread, BEFORE the device runs: hand the engine the room.
    pub fn wireRoom(
        self: *SidEngine,
        room: *const dsp.Room,
        gen: *const std.atomic.Value(u32),
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.room_seen = std.math.maxInt(u32);
    }

    /// ... and the layer the GRID's sends land in (M33). An SD column
    /// writes its CHIP's send, so this engine is where those bytes turn
    /// into gains — the player is the writer, `auto.gen` the news.
    pub fn wireAuto(self: *SidEngine, auto: *const dsp.fx.Auto) void {
        self.auto = auto;
        self.auto_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the SCOPE's probe (XVIII) a
    /// chip's own strip is pushed into when it is the armed source.
    pub fn wireProbe(self: *SidEngine, probe: *tapm.Probe) void {
        self.probe = probe;
    }

    /// The room changed: copy the chip fader + EQ stages (loadRoom's
    /// twin — span boundary, recompute only where a knob moved).
    fn loadRoom(self: *SidEngine) void {
        const r = self.room orelse return;
        for (0..MAX_SIDS) |ci| {
            const was_on = self.chip_on[ci];
            self.chip_on[ci] = r.chips[ci].fader.on;
            self.chip_tgt[ci] = dsp.dbToLin(r.chips[ci].fader.db);
            if (!was_on and self.chip_on[ci])
                self.chip_ramp[ci].snap(self.chip_tgt[ci]);
            self.chip_eq[ci].config(self.sample_rate, &r.chips[ci].eq);
            self.chip_send[ci] = dsp.fx.gainsOf(
                dsp.fx.autoChip(self.auto, ci, r.chip_send[ci]),
                &r.fx,
            );
            self.chip_sending[ci] = dsp.fx.anyGain(self.chip_send[ci]);
        }
    }

    pub fn deinit(self: *SidEngine) void {
        for (&self.sids) |*slot| {
            if (slot.*) |*s| s.deinit();
            slot.* = null;
        }
    }

    pub fn addSid(self: *SidEngine, model: Model, sampling: Sampling) !usize {
        for (&self.sids, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = try Sid.init(model, sampling, self.sample_rate);
                return i;
            }
        }
        return error.NoFreeSidSlot;
    }

    /// Put a chip in a NAMED slot (session 17): the rig's chip index and
    /// the engine's SID index are the same number, so "chip 2" means one
    /// thing from the cockpit row down to the register write. addSid's
    /// first-free search cannot promise that once a middle chip is
    /// parked. Replaces whatever was there.
    pub fn setSid(self: *SidEngine, idx: usize, model: Model, sampling: Sampling) !void {
        if (idx >= MAX_SIDS) return error.NoFreeSidSlot;
        if (self.sids[idx]) |*old| old.deinit();
        self.sids[idx] = try Sid.init(model, sampling, self.sample_rate);
        // XV — a NEW instance is what it was built as, and the want it
        // will be compared against is that same thing: a chip appearing
        // must not inherit the last chip's pending switch.
        self.model_want[idx].store(@intCast(@intFromEnum(model)), .release);
        self.model_have[idx] = model;
    }

    pub fn clearSid(self: *SidEngine, idx: usize) void {
        if (idx >= MAX_SIDS) return;
        if (self.sids[idx]) |*old| old.deinit();
        self.sids[idx] = null;
        self.model_have[idx] = null; // the next chip here re-lands its want
    }

    /// Swap ONE chip's model — the cockpit's per-row 6581/8580 switch.
    ///
    /// XV — LIVE. This only PUBLISHES; the swap itself happens at the
    /// next render span head (`applyModels`), so the switch may be
    /// flicked while the song plays and the note under it changes chip
    /// without a gap. Safe from either thread, and safe with no chip in
    /// the slot at all — a chip that appears later reads the want on its
    /// first render.
    pub fn setModelAt(self: *SidEngine, idx: usize, model: Model) void {
        if (idx >= MAX_SIDS) return;
        self.model_want[idx].store(@intCast(@intFromEnum(model)), .release);
    }

    /// XV — the model swap itself, at a span head, on the audio thread.
    /// One atomic load per chip per span when nothing moved.
    fn applyModels(self: *SidEngine) void {
        for (&self.sids, 0..) |*slot, i| {
            const s = &(slot.* orelse continue);
            // never @enumFromInt a byte another thread wrote: the want is
            // ours and can only be 0/1, but a bad byte would PANIC in a
            // Debug build on the audio thread, which is no place for it
            const want: Model =
                if (self.model_want[i].load(.acquire) == 1) .mos8580 else .mos6581;
            if (self.model_have[i]) |have| {
                if (have == want) continue;
            }
            s.setModel(want);
            self.model_have[i] = want;
        }
    }

    /// Configure a frame lane at an absolute rate (e.g. 50/100/200 Hz).
    pub fn setLane(self: *SidEngine, idx: usize, hz: f64) void {
        self.lanes[idx] = .{
            .samples_per_frame = @as(f64, @floatFromInt(self.sample_rate)) / hz,
            .countdown = 0, // first frame fires immediately
            .active = true,
        };
    }

    /// Latch the gate mask: RISEN voices get their shadowed control
    /// byte forced through with GATE cleared (a sustained note
    /// closes); falls do nothing — the next real gate-on passes on
    /// its own. Called at every render span head (= the mask lands
    /// sample-accurately), and ONCE at offline wire time (M39's s104
    /// find): a job stores its masks BEFORE the first render, but the
    /// first TICK's writes come before the first span head too — so
    /// without priming, every masked voice got one real gate-on and
    /// sang a whole chunk before the latch closed it. Priming makes a
    /// masked voice BORN gated (fresh shadows are 0, so the forced
    /// write is a no-op on a fresh chip).
    pub fn applyGateMask(self: *SidEngine) void {
        const gm = self.gate_mask.load(.acquire);
        if (gm == self.gate_applied) return;
        const risen = gm & ~self.gate_applied;
        self.gate_applied = gm;
        var vi: u4 = 0;
        while (vi < 12) : (vi += 1) {
            if (risen & (@as(u16, 1) << vi) == 0) continue;
            const ci: usize = vi / 3;
            const voice: usize = vi % 3;
            if (self.sids[ci]) |*s| s.write(
                @intCast(voice * 7 + 4),
                self.ctrl_shadow[ci][voice] & 0xFE,
            );
        }
    }

    pub fn requestSilence(self: *SidEngine) void {
        self.silence_request.store(true, .release);
    }

    /// EVERY chip, not just the first (session 19): a rig holds up to
    /// four, and a stop that silences one of them is not a stop — m64's
    /// instrument with no gate-off in its WF table kept playing on SID 2
    /// forever. A write to a parked slot is a no-op in the engine, so a
    /// 1SID render is unchanged.
    ///
    /// XXIII.c measured what a silenced chip still puts out and did NOT
    /// widen this: writing $18 (the main volume) to 0 as well makes it
    /// WORSE, not better (test1.zon: a 0.012 offset becomes 0.030).
    /// What is left is reSID's EXTERNAL FILTER, whose highpass steps by
    /// `w0hp*delta_t*(Vlp - Vhp) >> 20` in integers — under about 10000
    /// of a 734400 full scale that step TRUNCATES TO ZERO, so the DC it
    /// is there to remove gets stuck at up to ~1.2 % and stays. It is
    /// not a stop artifact: it rides every render, at every moment.
    /// GOTCHAS § THE WEB PLAYER has the measurement.
    fn silenceAll(self: *SidEngine) void {
        for (0..MAX_SIDS) |chip| {
            var v: u8 = 0;
            while (v < 3) : (v += 1) self.write(chip, v * 7 + 4, 0); // wave+gate off
        }
    }

    /// XXIII.c THE MIXER FLUSH — the CHIP STRIPS' half. `silenceAll`
    /// is the registers; this is the mixer state each chip's strip
    /// holds: the 3-band's ring memory, which would keep sounding for
    /// a few samples after the last register write. The graph calls it
    /// at a render span head, on the audio thread, with the rest of
    /// the flush.
    pub fn flushStrips(self: *SidEngine) void {
        for (&self.chip_eq) |*eq| eq.resetState();
        for (&self.chip_dc) |*d| d.reset();
    }

    pub fn write(self: *SidEngine, sid_idx: usize, addr: u8, value: u8) void {
        var v = value;
        // the ONE register funnel: control registers (4, 11, 18) are
        // shadowed, and a masked voice's GATE bit is forced to 0 —
        // FREQ/PW/waveform all flow, the oscillator keeps running
        if (addr < 21 and addr % 7 == 4 and sid_idx < MAX_SIDS) {
            const voice: usize = addr / 7;
            self.ctrl_shadow[sid_idx][voice] = value;
            const bit = @as(u16, 1) << @intCast(sid_idx * 3 + voice);
            if (self.gate_applied & bit != 0) v &= 0xFE;
        }
        if (self.sids[sid_idx]) |*s| s.write(addr, v);
    }

    /// Swap every live SID's model (the boot road and the fresh-song
    /// roads, which hand the whole rig one chip). XV — publishes, like
    /// setModelAt; the span head does the work.
    pub fn setModelAll(self: *SidEngine, model: Model) void {
        for (0..MAX_SIDS) |i| self.setModelAt(i, model);
    }

    /// THE SAMPLING KNOB (s64), rig-wide: every live chip, one method.
    /// False if any chip refused — reSID validates the ratio, and a rig
    /// half-switched would be the one state nothing on screen can say.
    ///
    /// ALLOCATES (the FIR rebuild). XV: call it inside the rack-silence
    /// handshake (`hush`), never bare against a running render.
    pub fn setSamplingAll(self: *SidEngine, sampling: Sampling) bool {
        var ok = true;
        for (&self.sids) |*slot| {
            if (slot.*) |*s| ok = s.setSampling(sampling, self.sample_rate) and ok;
        }
        return ok;
    }

    pub fn resetAll(self: *SidEngine) void {
        for (&self.sids) |*slot| {
            if (slot.*) |*s| s.reset();
        }
        for (&self.lanes) |*ln| ln.countdown = 0;
        // biquad ring state zeroes where its host resets (M17):
        // offline renders start deterministic, nothing rings across
        for (&self.chip_eq) |*eq| eq.resetState();
        for (&self.chip_dc) |*d| d.reset();
    }

    /// Add into an interleaved stereo f32 buffer, slicing at lane frames.
    /// `taps` (M32) runs parallel to `out`: a chip with a dialed send
    /// writes its own placed signal there as well as into the mix.
    /// This is the rack at THE DEFAULT SONG LEVEL (XIX): the self-tests,
    /// the pure-`.swm` roads and the unit tests — every session with no
    /// IT player to say otherwise. The player's hook calls `renderAt`.
    pub fn render(self: *SidEngine, out: []f32, taps: dsp.fx.Taps) void {
        self.renderAt(out, taps, 1.0);
    }

    /// ... at `level`, THE SONG LEVEL (XIX): IT's GV x MV as the player
    /// hands it in per span (`Player.songLevel`), folded into `gain` at
    /// the source so every strip stage, send, stem and meter downstream
    /// sees the level the mix will — the way the PCM voices' own
    /// `master` has always worked. 1.0 multiplies to the bit.
    pub fn renderAt(self: *SidEngine, out: []f32, taps: dsp.fx.Taps, level: f32) void {
        if (!self.enabled.load(.acquire)) {
            for (&self.env_pub) |*chip| {
                for (chip) |*e| e.store(0, .monotonic);
            }
            for (&self.chip_peak_pub) |*p| p.store(0, .monotonic);
            return;
        }
        // XV — THE HUSH. The UI thread is inside a chip right now
        // (rebuilding FIR tables, which allocate), so this rack touches
        // NOTHING: no lane advance, no register write, no clock. It adds
        // into `out`, so returning early IS its silence, and the player
        // around us keeps running — the transport never notices. The VU
        // pubs deliberately keep their last values: ~10 ms of held bars
        // reads as steady, ~10 ms of zeroed ones reads as a glitch.
        if (self.hush.load(.acquire)) return;
        // ... and the model each chip should be on, at the span head
        // where every register write already lands (XV: free, mid-note).
        self.applyModels();
        // ... and the stop's silence, on the same head (s136e)
        if (self.silence_request.swap(false, .acq_rel)) self.silenceAll();
        // the room's chip faders travel by generation (M17) — and the
        // grid's sends over them by their own (M33), which moves at row
        // rate while the room's moves at edit rate.
        if (self.room_gen) |rg| {
            const rgen = rg.load(.acquire);
            const agen = if (self.auto) |a| a.gen.load(.acquire) else self.auto_seen;
            if (rgen != self.room_seen or agen != self.auto_seen) {
                self.room_seen = rgen;
                self.auto_seen = agen;
                self.loadRoom();
            }
        }
        // the gate mask lands at the span boundary = sample-accurate.
        self.applyGateMask();
        const total = out.len / 2;
        var frame: usize = 0;
        while (frame < total) {
            // fire all due lane frames (register writes land here) — at
            // this absolute output frame (XXI.d, the ring's stamp)
            self.clock = self.clock_base + frame;
            for (&self.lanes, 0..) |*ln, li| {
                if (!ln.active) continue;
                while (ln.countdown <= 0) {
                    if (self.frame_fn) |ff| ff(self.frame_ctx.?, self, li);
                    ln.countdown += ln.samples_per_frame;
                }
            }
            // span until the nearest lane boundary
            var n: usize = @min(total - frame, self.tmp.len);
            for (&self.lanes) |*ln| {
                if (!ln.active) continue;
                const c_left: usize = @intFromFloat(@ceil(ln.countdown));
                n = @min(n, @max(c_left, 1));
            }
            self.renderSpan(out[frame * 2 .. (frame + n) * 2], n, taps.sub(frame, n), level);
            for (&self.lanes) |*ln| {
                if (ln.active) ln.countdown -= @floatFromInt(n);
            }
            frame += n;
        }
        // ship every live chip's ADSR levels to the UI (VU bars, flashes)
        for (&self.sids, 0..) |*slot, ci| {
            var e3: [3]u8 = @splat(0);
            if (slot.*) |*s| s.env(&e3);
            for (e3, 0..) |e, i| self.env_pub[ci][i].store(e, .monotonic);
        }
    }

    fn renderSpan(self: *SidEngine, out: []f32, n: usize, taps: dsp.fx.Taps, level: f32) void {
        const scale: f32 = (self.gain * level) / 32768.0;
        // XVIII THE SCOPE — the armed source, one relaxed load per span.
        // A SID probe is the CHIP and not a voice on purpose: reSID's
        // filter runs on the SUM of the selected voices, so a per-voice
        // trace could only ever be the pre-filter oscillator — a
        // picture of something you are not hearing (internal_docs/SETTLED.md).
        const pcode: u32 = if (self.probe) |pr| pr.armed() else 0;
        for (&self.sids, 0..) |*slot, ci| {
            if (slot.*) |*s| {
                s.render(self.tmp[0..n]);
                const g = self.panGains(ci);
                var peak: f32 = 0;
                const probing = tapm.codeIs(pcode, .sid_chip, ci);
                const eq = &self.chip_eq[ci];
                // THE STRIP'S HEAD (XXV.k/4): to float once, then the
                // DC blocker, then everything else. Before the EQ and
                // the fader ON PURPOSE — DUST's own comment says why
                // ("applied AFTER the DC blocker so there is no offset
                // for a moving gain to turn into a thump") — and
                // before the meter, so the number on screen is the
                // signal that leaves. All four branches below start
                // from `ftmp` now; three of them used to convert
                // inline.
                const fsrc = self.ftmp[0..n];
                for (self.tmp[0..n], 0..) |smp, i|
                    fsrc[i] = @as(f32, @floatFromInt(smp)) * scale;
                self.chip_dc[ci].process(fsrc);
                if (taps.any and self.chip_sending[ci]) {
                    // THE SENDING PATH (M32) — one honest route: to
                    // float, EQ, fader, pan into `stmp`, then add it
                    // and tap it. It costs a buffer, and it only ever
                    // runs for a chip whose send is actually dialed.
                    const st = self.stmp[0 .. n * 2];
                    if (eq.on) eq.processMono(self.ftmp[0..n]);
                    const tgt = self.chip_tgt[ci];
                    const ramp_frames: f32 =
                        @floatFromInt(@max(self.sample_rate / 1000, 1));
                    const d = (tgt - self.chip_ramp[ci].cur) / ramp_frames;
                    var fg = self.chip_ramp[ci].cur;
                    for (self.ftmp[0..n], 0..) |fv, i| {
                        var v = fv;
                        if (self.chip_on[ci]) {
                            if (fg != tgt) {
                                fg += d;
                                if ((d > 0 and fg > tgt) or
                                    (d < 0 and fg < tgt)) fg = tgt;
                            }
                            v = fv * fg;
                        }
                        peak = @max(peak, @abs(v));
                        if (probing) self.ftmp[i] = v; // read above, ours now
                        st[i * 2] = v * g[0];
                        st[i * 2 + 1] = v * g[1];
                    }
                    if (self.chip_on[ci]) self.chip_ramp[ci].cur = fg;
                    for (st, 0..) |v, i| out[i] += v;
                    taps.addStrip(st, self.chip_send[ci]);
                    // XVIII: THE PROBE, on this path too. This block
                    // `continue`s past the push at the loop's foot, so
                    // the probe must be fed HERE — the s115a wiring
                    // wrote `ftmp` above and then never shipped it, and
                    // every chip with a send dialed scoped "silent"
                    // (m64, s119: his test1.zon sends both chips to the
                    // reverb). Same samples as the meter: post-EQ,
                    // post-fader, pre-pan.
                    if (probing) if (self.probe) |pr| pr.ring.pushMono(self.ftmp[0..n]);
                    const prev0: f32 =
                        @bitCast(self.chip_peak_pub[ci].load(.monotonic));
                    self.chip_peak_pub[ci].store(
                        @bitCast(@max(peak, prev0)),
                        .monotonic,
                    );
                    continue;
                }
                if (eq.on) {
                    // the EQ path (I.3c): filter MONO in place, then
                    // fader + pan-add off the floats — the meter stays
                    // post-EQ post-fader pre-pan (the strip you hear)
                    eq.processMono(self.ftmp[0..n]);
                    if (!self.chip_on[ci]) {
                        for (self.ftmp[0..n], 0..) |v, i| {
                            out[i * 2] += v * g[0];
                            out[i * 2 + 1] += v * g[1];
                            peak = @max(peak, @abs(v));
                        }
                    } else {
                        const tgt = self.chip_tgt[ci];
                        const ramp_frames: f32 =
                            @floatFromInt(@max(self.sample_rate / 1000, 1));
                        const d = (tgt - self.chip_ramp[ci].cur) / ramp_frames;
                        var fg = self.chip_ramp[ci].cur;
                        for (self.ftmp[0..n], 0..) |fv, i| {
                            if (fg != tgt) {
                                fg += d;
                                if ((d > 0 and fg > tgt) or
                                    (d < 0 and fg < tgt)) fg = tgt;
                            }
                            const v = fv * fg;
                            out[i * 2] += v * g[0];
                            out[i * 2 + 1] += v * g[1];
                            peak = @max(peak, @abs(v));
                            if (probing) self.ftmp[i] = v;
                        }
                        self.chip_ramp[ci].cur = fg;
                    }
                } else if (!self.chip_on[ci]) {
                    // the fader-bypassed path: pan-add straight off
                    // the strip head (the peak scan is a pure read —
                    // M17, and `ftmp` already holds what the probe
                    // wants)
                    for (self.ftmp[0..n], 0..) |v, i| {
                        out[i * 2] += v * g[0];
                        out[i * 2 + 1] += v * g[1];
                        peak = @max(peak, @abs(v));
                    }
                } else {
                    // the chip's fader rides the MONO signal pre-pan
                    // (the chip is a mono source placed in the room),
                    // ramped per frame like a voice gain
                    const tgt = self.chip_tgt[ci];
                    const ramp_frames: f32 =
                        @floatFromInt(@max(self.sample_rate / 1000, 1));
                    const d = (tgt - self.chip_ramp[ci].cur) / ramp_frames;
                    var fg = self.chip_ramp[ci].cur;
                    for (self.ftmp[0..n], 0..) |fv, i| {
                        if (fg != tgt) {
                            fg += d;
                            if ((d > 0 and fg > tgt) or
                                (d < 0 and fg < tgt)) fg = tgt;
                        }
                        const v = fv * fg;
                        out[i * 2] += v * g[0];
                        out[i * 2 + 1] += v * g[1];
                        peak = @max(peak, @abs(v));
                        if (probing) self.ftmp[i] = v;
                    }
                    self.chip_ramp[ci].cur = fg;
                }
                // XVIII: every branch above left the chip's own MONO
                // strip in ftmp (the EQ path already had it there) —
                // post-EQ, post-fader, pre-pan, the meter's own point.
                if (probing) if (self.probe) |pr| pr.ring.pushMono(self.ftmp[0..n]);
                // max-accumulate; the UI swap(0)s per frame, so the
                // meter is the exact peak since its last read
                const prev: f32 =
                    @bitCast(self.chip_peak_pub[ci].load(.monotonic));
                self.chip_peak_pub[ci].store(
                    @bitCast(@max(peak, prev)),
                    .monotonic,
                );
            }
        }
    }

    /// Constant-power L/R gains for a chip's pan. A real 2SID rig places
    /// its chips in the room, and that placement is half the reason to
    /// want a second one before you are even out of voices — so the pan
    /// is DUET's, not the module's: .swm carries no stereo field, and
    /// export drops it with a receipt.
    ///
    /// Centre returns unity EXACTLY, as an early out rather than as
    /// cos(pi/4)*sqrt2 — that product is 1.0000001 in f32, which shifted
    /// enough samples across a PCM16 rounding boundary to break the
    /// byte-identical A/B against the pre-rig renderer. A centred chip
    /// has to be the old mixer to the last bit, not to within a ULP.
    fn panGains(self: *const SidEngine, idx: usize) [2]f32 {
        const p8 = self.pan[idx].load(.monotonic);
        if (p8 == 0) return .{ 1.0, 1.0 };
        const p = @as(f32, @floatFromInt(p8)) / 100.0; // -1..1
        const theta = (p + 1.0) * (std.math.pi / 4.0); // 0..pi/2
        return .{ @cos(theta) * SQRT2, @sin(theta) * SQRT2 };
    }
};
