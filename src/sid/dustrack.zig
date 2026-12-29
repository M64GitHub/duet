//! THE DUST RACK — the reSID side of the synth (XIII.a).
//!
//! `dust.zig` is the pure core: it decides what to write. This is the
//! glue that owns the hardware — ONE FULL reSID INSTANCE PER ARMED
//! SLOT, three voices and a filter each — and renders them into the
//! session's stereo bus. It sits beside `SidEngine` and is built the
//! same way: instances constructed in the DEVICE-STOPPED CYCLE (reSID's
//! FIR setup allocates; the audio thread may never see a half-built
//! chip), registers written at span boundaries, everything published to
//! the UI through atomics.
//!
//! WHERE IT RENDERS. Strict DUET means an IT module always exists, so
//! the player always exists — and the player is where a DUST slot's
//! notes come from. The rack therefore renders INSIDE the player's
//! spans, exactly like the hybrid's chips do (`sid_render_fn`), so a
//! note dispatched at a tick boundary is heard from that boundary's
//! sample and not from the next callback.
//!
//! BORN UNARMED. Nothing here allocates, renders or writes until a slot
//! is armed. A session with no slot on is byte-for-byte the session
//! DUET had before the synth existed.
//!
//! THE STRIP (XIII.b+). Each armed slot is a full console strip now, the
//! chip strip's own shape and order: DC blocker, 3-band EQ, fader, PAN,
//! then the add into the stereo bus with the four SENDS tapped off the
//! placed signal. Every stage is BORN BYPASSED and the bypassed path is
//! literally the XIII.a loop, so an undialed room renders sample for
//! sample what it rendered before the strips existed. The knobs ride
//! `dsp.Room.dust[]`/`dust_pan[]`/`dust_send[]` and travel by
//! GENERATION, the SidEngine's own contract — no device stop for a
//! fader. The MUTE is a mask the UI composes (glance + solo), read once
//! per render call at a span boundary: a muted slot still renders and
//! still advances, it just does not arrive.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const dust = @import("dust.zig");
const engine = @import("engine.zig");
const sidrig = @import("rig.zig");
const dsp = @import("../audio/dsp.zig");
const tapm = @import("../audio/tap.zig"); // XVIII THE SCOPE: the probe
const inplace = @import("../inplace.zig"); // XXIX.B2: the rack is built through a pointer
const fm = @import("fm.zig"); // XXX DUST FM: the operator graph

pub const MAX = sidrig.MAX_DUST;

/// The mixer normalisation — THE FAMILY ALIGNMENT (s105, m64's
/// ruling; duskrack.zig's GAIN tells the whole law): 0.33 put
/// --dust-test at 0.224 peak beside s105's `PCM_MASTER` 1.2 (it rode
/// `SidEngine`'s 0.55 before — chip level, dust-test 0.373, ~4.4 dB
/// over the IT reference). XIX.c (s117) took that 1.2 off every
/// family: 0.33/1.2 = 0.275 puts --dust-test at 0.186 = -14.6 dBFS,
/// the IT law's 0.1875 at MV 48 within 0.05 dB.
const GAIN: f32 = 0.275;

/// The engine's own pan normaliser (`SidEngine.panGains`, same law and
/// the same reason): constant power, and CENTRE RETURNS UNITY EXACTLY
/// as an early out — cos(pi/4)*sqrt2 is 1.0000001 in f32, which is
/// enough to move samples across a PCM16 rounding boundary and break the
/// byte-identical A/B against the pre-strip renderer.
const SQRT2: f32 = std.math.sqrt2;

// ------------------------------------------------------------- XXX: THE FM
//
// DUST's FM extension at the chip (dust.FmPatch, fm.GraphVoice). The note
// engine in dust.zig is untouched: the rack READS each voice's gate and
// pitch out of the slot's own register shadow (what the funnel last
// wrote), and while a patch's FM is on it renders that slot ONE SAMPLE AT
// A TIME — per voice the operators and the frequency register, then a
// sample of reSID, then the bend and the mix — before the patch level,
// the strip, the meters and the sends, which do not change. Three voices,
// three operator sets (each follows its own voice's pitch); the SID has
// one output, so voice 1's operators alone bend it. FM's per-sample
// writes go straight to the chip: the trace (XIII.f) keeps the funnel's.

/// the lock's window cap: modulators down to 8 Hz into the SID average
/// over their whole period (C-0 at ratio 0.5)
const FM_LOCK_S: f64 = 0.125;
/// the bend's ring at 48 kHz (scaled with the rate): index 8 fits at C-1
const FM_BEND_48K: usize = 16384;

pub const FmSlot = struct {
    voices: [3]fm.GraphVoice,
    lock: [3][]f64,
    bend: []f64,
    /// the section the voices were tuned from; an edit re-tunes them
    cached: dust.FmPatch = .{},
    /// the last span ran FM (so a switch-off can hand the chip back)
    live: bool = false,
    /// per voice: a note has started since FM went on; its gate and
    /// register as the funnel last left them
    started: [3]bool = @splat(false),
    gate: [3]bool = @splat(false),
    base: [3]u16 = @splat(0),
    /// Phase 3: the pulse width (per voice) / the cutoff (voice 1's) was
    /// written by FM last span — so switching the target off gives the
    /// funnel's value back once
    pw_live: [3]bool = @splat(false),
    cut_live: bool = false,
    /// the CARRIER the sounding voices were pitched at — a route moving it
    /// (Phase 3+, `fm_carrier`) re-pitches them at the next span head
    carrier: f64 = 1,
    /// the slot's `note_trig` as last seen (XXXV.1): it counts every note,
    /// also one whose gate never moved
    trig: u8 = 0,

    fn create(a: std.mem.Allocator, rate: u32) !*FmSlot {
        const rf: f64 = @floatFromInt(@max(rate, 1));
        const lock_len: usize = @intFromFloat(@ceil(FM_LOCK_S * rf));
        const bend_len: usize = FM_BEND_48K * @max(@as(usize, (rate + 47_999) / 48_000), 1);
        const st = try a.create(FmSlot);
        errdefer a.destroy(st);
        const bend = try a.alloc(f64, bend_len);
        errdefer a.free(bend);
        var lock: [3][]f64 = undefined;
        var made: usize = 0;
        errdefer for (lock[0..made]) |l| a.free(l);
        for (&lock) |*l| {
            l.* = try a.alloc(f64, lock_len);
            made += 1;
        }
        st.* = .{
            .voices = undefined,
            .lock = lock,
            .bend = bend,
        };
        for (0..3) |v| st.voices[v] = fm.GraphVoice.init(.{}, rf, .{
            .bend = if (v == 0) bend else &.{},
            .lock = lock[v],
        });
        return st;
    }

    fn destroy(self: *FmSlot, a: std.mem.Allocator) void {
        for (self.lock) |l| a.free(l);
        a.free(self.bend);
        a.destroy(self);
    }
};

comptime {
    // the in-place rule (XXIX.B2) begins at 4 KB; FmSlot is built by a
    // plain create + assignment, so it must stay under it
    std.debug.assert(@sizeOf(FmSlot) < 4096);
}

/// One slot's register sink: the rack plus WHICH instance.
const Wire = struct {
    rack: *DustRack,
    slot: u8,

    fn write(ctx: *anyopaque, reg: u8, val: u8, src: dust.Src) void {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        // XIII.f — THE TRACE tees off here, attribution and all; the
        // chip itself never reads `src`. Offline roads only: nothing
        // live ever installs a trace_fn, so the audio thread pays one
        // null check and no more.
        if (w.rack.trace_fn) |tf|
            tf(w.rack.trace_ctx, w.rack.trace_now, w.slot, reg, val, src);
        if (w.rack.sids[w.slot]) |*s| s.write(reg, val);
    }

    /// XXXV.1 — a note's gate has just risen: never into the wrap.
    fn rise(ctx: *anyopaque, v: u8) void {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        if (w.rack.sids[w.slot]) |*s| s.full(v);
    }
};

/// XIII.f — the trace's sink: WHO wrote WHAT and WHEN. `t` is the
/// absolute sample the write lands on (span head + offset — the same
/// instant `put` made it sample-accurate), `slot` the SYN index 0-3.
pub const TraceFn = *const fn (
    ctx: *anyopaque,
    t: u64,
    slot: u8,
    reg: u8,
    val: u8,
    src: dust.Src,
) void;

pub const DustRack = struct {
    sample_rate: u32,
    /// The pure per-slot state. The PLAYER points straight at these
    /// (they are pure Zig, so `player.zig` stays reSID-free) and the UI
    /// pushes notes into their rings.
    slots: [MAX]dust.Slot = @splat(.{}),
    sids: [MAX]?engine.Sid = @splat(null),
    wires: [MAX]Wire = undefined,
    dc: [MAX]dust.DcBlock = @splat(.{}),
    /// Armed slots, audio-side. The rig's `dust[i].on` is the UI's copy
    /// of the same fact; this one is only ever written in the
    /// device-stopped cycle.
    on: [MAX]bool = @splat(false),
    /// Nothing renders until this is true — the SidEngine's own switch.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XV THE LIVE KNOBS — the rack-silence handshake, the SidEngine's
    /// field verbatim and for the same reason: SAMPLING QUALITY rebuilds
    /// reSID's FIR tables and that allocates, so the UI thread raises
    /// this, waits for the audio thread to leave, re-samples all four
    /// slots and drops it. `hushedResample` in main.zig owns the protocol.
    hush: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XV — the chip each SLOT should be on, as `@intFromEnum(Model)`.
    ///
    /// A SLOT FACT, NEVER A PATCH FACT (m64's ruling, s109). The cockpit
    /// ring writes it, the span head applies it, and the SYN column's
    /// mid-song patch switch cannot touch it — which is why re-pointing
    /// a live slot at another D## can no longer move its hardware.
    model_want: [MAX]std.atomic.Value(u8) =
        @splat(std.atomic.Value(u8).init(0)),
    /// ... and what each instance IS on. AUDIO THREAD ONLY; null = no
    /// instance, so the next arm lands its want on the first render.
    model_have: [MAX]?sidrig.Model = @splat(null),

    // ---- XIII.b+: THE STRIP ------------------------------------------
    //
    // The room, read by GENERATION at a span boundary (the SidEngine's
    // contract verbatim). null = no console wired = the XIII.a loop.
    room: ?*const dsp.Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    room_seen: u32 = std.math.maxInt(u32),
    /// XIII.e — THE GRID'S OWN SENDS (M33's letters, on a SYN column at
    /// last). Read exactly as the SidEngine reads it: by generation, at
    /// a span boundary, folded into the strip's gains where a row wrote
    /// one. Null = no transport = the console's amounts alone.
    auto: ?*const dsp.fx.Auto = null,
    auto_seen: u32 = std.math.maxInt(u32),
    /// XVIII THE SCOPE's probe — the Engine's own instance (XXI.a).
    probe: ?*tapm.Probe = null,
    /// Per-slot MUTE, bit per slot — the console's glance composed with
    /// SOLO by `publishMixMasks`, exactly like the engine's gate mask.
    /// A muted slot renders and advances; only the arrival is dropped.
    mute: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    fader_on: [MAX]bool = @splat(false),
    fader_tgt: [MAX]f32 = @splat(1.0),
    ramp: [MAX]dsp.GainRamp = @splat(.{}),
    /// XIII.e+ — THE PATCH'S OWN LEVEL, ramped. It is not a strip stage
    /// (the strip is the console's; this is the instrument's), so it
    /// has its own ramp and it sits BEFORE the strip — but it borrows
    /// the fader's millisecond, because the reason both exist is the
    /// same: a gain that jumps is a click.
    amp_ramp: [MAX]dsp.GainRamp = @splat(.{}),
    /// MONO, between the slot's render and the pan-add — a SYN strip is
    /// a mono source placed in the room, the chip strip's own model.
    eq: [MAX]dsp.Eq3 = @splat(.{}),
    pan: [MAX]i8 = @splat(0),
    send_g: [MAX][dsp.fx.N_UNITS]f32 = @splat(@splat(0)),
    sending: [MAX]bool = @splat(false),
    /// The placed stereo contribution, built only for a slot whose send
    /// is actually dialed — so the tap and the mix add read the same
    /// samples (the chip's `stmp`, one synth over).
    stmp: [dsp.SPAN_FRAMES * 2]f32 = undefined,

    // ---- XIII.f: THE TRACE (offline only) ---------------------------
    //
    // Installed by the CLI's render road between Job.create and the
    // stepping, NEVER by a live session — the sink allocates, and the
    // hard rule stands. With trace_fn null (the only live state) the
    // render loop pays one branch per span cut and the funnel one null
    // check per real write.
    trace_fn: ?TraceFn = null,
    trace_ctx: *anyopaque = undefined,
    /// Absolute samples rendered before the current span.
    trace_base: u64 = 0,
    /// The absolute sample the NEXT funnel write belongs to — kept
    /// current at every point a slot can write (drain at the span head,
    /// tickDue at each cut).
    trace_now: u64 = 0,

    /// Per-slot peak of the last span (post-DC, pre-master), f32 bits —
    /// the strip meter and the grid's column VU. Pure reads; the UI
    /// swaps them to zero.
    peak_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    /// Per-slot envelope level (the loudest of the three voices, 0-255)
    /// — reSID's own ADSR counters, the same source the chips' VU bars
    /// read, so a SYN column's meter is the chip's truth and not a
    /// guess.
    env_pub: [MAX]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0)),
    /// XVIII.d THE MOD STRIP — the four LFO outputs and the two mod
    /// envelopes of this slot, one word (dust.packModStrip), published
    /// with the meters. `mod_live_pub` says which of them are ARMED on
    /// the patch: a stopped LFO reads zero and so does one sitting at
    /// its centre, and the strip must not draw those the same.
    mod_pub: [MAX]atomic64.Value(u64) = @splat(atomic64.Value(u64).init(0)),
    mod_live_pub: [MAX]std.atomic.Value(u16) = @splat(std.atomic.Value(u16).init(0)),

    // ---- XIII.b: THE BUDGET, made visible ---------------------------
    //
    // DESIGN-DUST §6.2: the TABLES face's status row IS the write budget
    // — push a scan toward 4 kHz and watch the number climb BEFORE you
    // hear it. Counted on the audio thread in the slot's own plain u32s,
    // summed here over a window and published as rates.
    /// Register writes per second, per slot.
    writes_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    /// Table steps per second, per slot (all four tables together).
    steps_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    /// The worst single callback in the window — the number that says
    /// whether a spike can still fit in a block.
    peak_writes_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    acc_frames: [MAX]u32 = @splat(0),
    acc_writes: [MAX]u32 = @splat(0),
    acc_steps: [MAX]u32 = @splat(0),
    acc_peak: [MAX]u32 = @splat(0),

    /// XXX — the allocator a slot's FM state comes from (the Engine's).
    /// Null: no FM at all (a bare rack, a self-test); the patch plays as
    /// plain DUST.
    gpa: ?std.mem.Allocator = null,
    /// XXX — per slot, made at `arm` (device stopped), freed at `park`
    fm_state: [MAX]?*FmSlot = @splat(null),

    /// one slot's span at a time (THE SPAN, `dsp.SPAN_FRAMES`, XXIX.B5)
    tmp: [dsp.SPAN_FRAMES]i16 = undefined,
    ftmp: [dsp.SPAN_FRAMES]f32 = undefined,

    /// Build the rack IN PLACE (XXIX.B2): every field its declared
    /// default through the pointer — never a 62 KB value returned on the
    /// stack, never a constant image of the struct — then the blockers'
    /// corner for this rate.
    pub fn init(self: *DustRack, sample_rate: u32) void {
        inplace.init(self, .{ .sample_rate = sample_rate });
        for (&self.dc) |*d| d.config(sample_rate);
    }

    /// XXX — the allocator FM's per-slot state comes from; set before
    /// `arm` (the Engine does, in its device-stopped cycle).
    pub fn useAllocator(self: *DustRack, a: std.mem.Allocator) void {
        self.gpa = a;
    }

    /// UI thread, BEFORE the device runs: hand the rack the console.
    /// (`SidEngine.wireRoom`'s twin — same contract, same thread rule.)
    pub fn wireRoom(
        self: *DustRack,
        room: *const dsp.Room,
        gen: *const std.atomic.Value(u32),
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.room_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the layer the GRID's sends
    /// land in (`SidEngine.wireAuto`'s twin, same contract).
    pub fn wireAuto(self: *DustRack, auto: *const dsp.fx.Auto) void {
        self.auto = auto;
        self.auto_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the SCOPE's probe (XVIII) a
    /// slot's strip is pushed into when it is the armed source.
    pub fn wireProbe(self: *DustRack, probe: *tapm.Probe) void {
        self.probe = probe;
    }

    /// The room changed: copy each slot's strip stages (loadRoom's twin,
    /// span boundary, coefficients recomputed only where a knob moved).
    fn loadRoom(self: *DustRack) void {
        const r = self.room orelse return;
        for (0..MAX) |s| {
            const was_on = self.fader_on[s];
            self.fader_on[s] = r.dust[s].fader.on;
            self.fader_tgt[s] = dsp.dbToLin(r.dust[s].fader.db);
            if (!was_on and self.fader_on[s]) self.ramp[s].snap(self.fader_tgt[s]);
            self.eq[s].config(self.sample_rate, &r.dust[s].eq);
            self.pan[s] = r.dust_pan[s];
            self.send_g[s] = dsp.fx.gainsOf(
                dsp.fx.autoDust(self.auto, s, r.dust_send[s]),
                &r.fx,
            );
            self.sending[s] = dsp.fx.anyGain(self.send_g[s]);
        }
    }

    /// XXX — this slot's FM state when its patch has FM on (re-tuned when
    /// the section was edited); null otherwise, and a slot that just
    /// switched FM OFF gets its funnel's frequencies back on the chip.
    fn fmCheck(self: *DustRack, s: usize, sid: *engine.Sid) ?*FmSlot {
        const st = self.fm_state[s] orelse return null;
        const p = self.slots[s].patch() orelse {
            if (st.live) fmStop(&self.slots[s], sid, st);
            return null;
        };
        if (!p.fm.on) {
            if (st.live) fmStop(&self.slots[s], sid, st);
            return null;
        }
        // XXX.2c — what the routes and macros add rides on top: the rack
        // plays the EFFECTIVE section, and a moved amount re-tunes like an
        // edit does (phases, envelopes and history kept). With nothing
        // routed it is the dialed section, bit for bit.
        const m = &self.slots[s].mods;
        const eff = p.fm.withAll(m);
        if (!st.live or !std.meta.eql(st.cached, eff)) {
            st.cached = eff;
            const g = eff.graph();
            const gb = fm.withoutBend(g);
            for (0..3) |v| st.voices[v].retune(if (v == 0) g else gb);
            if (!st.live) {
                st.started = @splat(false);
                st.gate = @splat(false);
            }
            st.live = true;
        }
        return st;
    }

    fn fmStop(slot: *const dust.Slot, sid: *engine.Sid, st: *FmSlot) void {
        for (0..3) |v| {
            const r0 = v * 7;
            if (slot.shadow_set[r0]) sid.write(@intCast(r0), slot.shadow[r0]);
            if (slot.shadow_set[r0 + 1]) sid.write(@intCast(r0 + 1), slot.shadow[r0 + 1]);
            if (st.pw_live[v]) restorePw(slot, sid, v);
        }
        if (st.cut_live) restoreCut(slot, sid);
        st.pw_live = @splat(false);
        st.cut_live = false;
        st.live = false;
    }

    /// Phase 3 — the funnel's own pulse width / cutoff back on the chip.
    fn restorePw(slot: *const dust.Slot, sid: *engine.Sid, v: usize) void {
        const r0 = v * 7;
        sid.write(@intCast(r0 + 2), slot.shadow[r0 + 2]);
        sid.write(@intCast(r0 + 3), slot.shadow[r0 + 3]);
    }
    fn restoreCut(slot: *const dust.Slot, sid: *engine.Sid) void {
        sid.write(0x15, slot.shadow[0x15]);
        sid.write(0x16, slot.shadow[0x16]);
    }

    /// An audio-rate offset as a register step: rounded, NaN-safe.
    fn fmStep(x: f64) i32 {
        if (!std.math.isFinite(x)) return 0;
        return @intFromFloat(std.math.clamp(@round(x), -1.0e6, 1.0e6));
    }

    /// The FM span: per sample, per voice, the gate and the pitch out of
    /// the funnel's shadow, the operators and the frequency register; one
    /// sample of reSID; then the bend and the mix, in the rack's own scale
    /// (`gl` per chip LSB — the plain road's conversion).
    fn renderFm(self: *DustRack, s: usize, sid: *engine.Sid, st: *FmSlot, f: []f32, gl: f32) void {
        const slot = &self.slots[s];
        const p = slot.patch().?;
        // the EFFECTIVE section's carrier (a route may move it): a sounding
        // voice follows it without a restart, the way a glide moves it
        const carrier = st.cached.carrierRatio();
        if (carrier != st.carrier) {
            for (0..3) |v| {
                if (st.started[v]) st.voices[v].setPitch(st.voices[v].note_hz, carrier);
            }
            st.carrier = carrier;
        }
        const scale: f64 = @as(f64, gl) * 32768.0;
        const sid_gain: f64 = st.voices[0].g.out[fm.MAX_OPS];
        // Phase 3: a target switched off since the last span hands the
        // register back to the funnel, once
        for (0..3) |v| {
            const on = st.voices[v].g.pwOn();
            if (st.pw_live[v] and !on) restorePw(slot, sid, v);
            st.pw_live[v] = on and p.voice_enable[v];
        }
        {
            const on = st.voices[0].g.cutOn();
            if (st.cut_live and !on) restoreCut(slot, sid);
            st.cut_live = on and p.voice_enable[0];
        }
        // XXXV.1 — RETRIG NOTE: a note whose gate fell and rose inside one
        // instant, or (SRC on an envelope) never moved, is no edge below.
        // Forget the gate and it is one; a voice the strum still holds back
        // strikes on its own rise.
        const trig = slot.note_trig.load(.monotonic);
        if (trig != st.trig) {
            st.trig = trig;
            if (p.fm.retrig == .note) for (0..3) |v| {
                if (slot.shadow[v * 7 + 4] & 1 == 1) st.gate[v] = false;
            };
        }
        for (0..f.len) |k| {
            for (0..3) |v| {
                if (!p.voice_enable[v]) continue;
                const r0 = v * 7;
                const gate = (slot.shadow[r0 + 4] & 1) == 1;
                const base: u16 = @as(u16, slot.shadow[r0]) | (@as(u16, slot.shadow[r0 + 1]) << 8);
                const vc = &st.voices[v];
                const hz = @as(f64, @floatFromInt(base)) / fm.REG_PER_HZ;
                if (gate and !st.gate[v]) {
                    vc.noteOn(hz, carrier);
                    st.started[v] = true;
                    st.base[v] = base;
                } else if (st.started[v] and base != st.base[v]) {
                    vc.setPitch(hz, carrier);
                    st.base[v] = base;
                }
                if (!gate and st.gate[v]) vc.noteOff();
                st.gate[v] = gate;
                if (!st.started[v]) continue;
                vc.ops();
                const reg = vc.sidReg();
                sid.write(@intCast(r0), @truncate(reg));
                sid.write(@intCast(r0 + 1), @truncate(reg >> 8));
                // Phase 3 — THE SID'S OWN TARGETS, over the funnel's values
                // (its shadow: the patch, the pulse and filter tables, the
                // routes), every sample
                if (vc.g.pwOn()) {
                    const pw0: i32 = @as(i32, slot.shadow[r0 + 2]) | (@as(i32, slot.shadow[r0 + 3] & 0x0F) << 8);
                    const pw: u16 = @intCast(std.math.clamp(pw0 + fmStep(vc.pwOff()), 0, 4095));
                    sid.write(@intCast(r0 + 2), @truncate(pw));
                    sid.write(@intCast(r0 + 3), @truncate(pw >> 8));
                }
                if (v == 0 and vc.g.cutOn()) {
                    // ONE filter on the chip: voice 1's operators drive it
                    const c0: i32 = (@as(i32, slot.shadow[0x16]) << 3) | (slot.shadow[0x15] & 7);
                    const cut: u16 = @intCast(std.math.clamp(c0 + fmStep(vc.cutOff()), 0, 2047));
                    sid.write(0x15, @truncate(cut & 7));
                    sid.write(0x16, @truncate(cut >> 3));
                }
                if (vc.takeSync()) {
                    // HARD SYNC: the test bit zeroes the oscillator ON THE
                    // WRITE (reSID wave.cc), so set-then-clear before this
                    // sample's clock restarts the voice at phase 0
                    const ctl = slot.shadow[r0 + 4];
                    sid.write(@intCast(r0 + 4), ctl | 0x08);
                    sid.write(@intCast(r0 + 4), ctl);
                }
            }
            sid.render(self.tmp[k .. k + 1]);
            f[k] = @as(f32, @floatFromInt(self.tmp[k])) * gl;
            self.dc[s].process(f[k .. k + 1]);
            const dry: f64 = f[k];
            const bends = p.voice_enable[0] and st.started[0];
            const heard = if (bends) st.voices[0].bendSid(dry, scale) else dry;
            var o: f64 = if (sid_gain != 0) sid_gain * heard else 0;
            for (0..3) |v| {
                if (!p.voice_enable[v] or !st.started[v]) continue;
                o = st.voices[v].addOps(o, scale);
                st.voices[v].endSample(dry, scale);
            }
            f[k] = @floatCast(o);
        }
    }

    /// Constant-power L/R gains for a slot's pan (the engine's law).
    fn panGains(self: *const DustRack, slot: usize) [2]f32 {
        const p8 = self.pan[slot];
        if (p8 == 0) return .{ 1.0, 1.0 };
        const p = @as(f32, @floatFromInt(p8)) / 100.0; // -1..1
        const theta = (p + 1.0) * (std.math.pi / 4.0); // 0..pi/2
        return .{ @cos(theta) * SQRT2, @sin(theta) * SQRT2 };
    }

    /// UI thread, device stopped. Wires the slot's ring to its own
    /// instance and hands it the session's LIVE patch bank.
    pub fn arm(
        self: *DustRack,
        slot: usize,
        bank: *const [dust.PATCHES]dust.Patch,
        patch: u8,
        model: sidrig.Model,
        quality: sidrig.Quality,
    ) !void {
        if (slot >= MAX) return error.DustSlotOutOfRange;
        // XV — THE MODEL COMES FROM THE SLOT, handed in by the rig. The
        // patch is asked only what it SOUNDS like; what it sounds like
        // ON is the slot's own switch.
        if (self.sids[slot]) |*old| old.deinit();
        self.sids[slot] = try engine.Sid.init(
            @enumFromInt(@intFromEnum(model)),
            @enumFromInt(@intFromEnum(quality)),
            self.sample_rate,
        );
        self.model_want[slot].store(@intCast(@intFromEnum(model)), .release);
        self.model_have[slot] = model;
        self.wires[slot] = .{ .rack = self, .slot = @intCast(slot) };
        self.slots[slot] = .{
            .bank = bank,
            .patch_idx = @min(patch, dust.PATCHES - 1),
            .home = @min(patch, dust.PATCHES - 1),
            .write_fn = Wire.write,
            .write_ctx = &self.wires[slot],
            .rise_fn = Wire.rise,
            // the scan engine measures its Hz against THIS rate, and its
            // per-tick/per-row modes against the clock the player
            // publishes each tick (`setClock`)
            .clock = .{ .sample_rate = @floatFromInt(@max(self.sample_rate, 1)) },
            // fixed per slot, never from a clock: THE DETERMINISM LAW
            .seed = 0x5EED_D057 ^ (@as(u32, @intCast(slot)) *% 0x9E37_79B9),
        };
        self.dc[slot].config(self.sample_rate);
        self.dc[slot].reset();
        // XIII.e+ — a fresh instance starts at the level the patch
        // says, not at the one the last patch in this slot left behind:
        // an arm is not a fade-in.
        self.amp_ramp[slot].snap(self.slots[slot].ampGain());
        // XXX — FM's state, made here where allocating is allowed; a fresh
        // instance starts with no note known
        if (self.gpa) |a| {
            if (self.fm_state[slot] == null) self.fm_state[slot] = try FmSlot.create(a, self.sample_rate);
            const st = self.fm_state[slot].?;
            st.live = false;
            st.started = @splat(false);
            st.gate = @splat(false);
            st.trig = 0;
        }
        self.on[slot] = true;
    }

    /// ... and park it: the instance goes, the column keeps its bytes.
    pub fn park(self: *DustRack, slot: usize) void {
        if (slot >= MAX) return;
        self.on[slot] = false;
        if (self.sids[slot]) |*s| s.deinit();
        self.sids[slot] = null;
        self.model_have[slot] = null; // the next arm re-lands its want
        self.slots[slot] = .{};
        self.amp_ramp[slot].snap(1.0);
        if (self.fm_state[slot]) |st| {
            if (self.gpa) |a| st.destroy(a);
            self.fm_state[slot] = null;
        }
        self.peak_pub[slot].store(0, .monotonic);
        self.env_pub[slot].store(0, .monotonic);
        self.mod_pub[slot].store(0, .monotonic);
        self.mod_live_pub[slot].store(0, .monotonic);
        self.writes_pub[slot].store(0, .monotonic);
        self.steps_pub[slot].store(0, .monotonic);
        self.peak_writes_pub[slot].store(0, .monotonic);
        self.acc_frames[slot] = 0;
        self.acc_writes[slot] = 0;
        self.acc_steps[slot] = 0;
        self.acc_peak[slot] = 0;
        // the strip's own memory goes with the instance: a re-armed slot
        // starts from its knobs, never from the last one's ring
        self.eq[slot].resetState();
        self.room_seen = std.math.maxInt(u32); // ... and re-reads them
    }

    pub fn deinit(self: *DustRack) void {
        for (0..MAX) |s| self.park(s);
        self.enabled.store(false, .release);
    }

    /// XV — THE SLOT'S CHIP, LIVE. The cockpit's `off > 8580 > 6581`
    /// ring calls this; the swap itself happens at the next render span
    /// head, mid-note, for free (see `engine.Sid.setModel`). Safe on a
    /// parked slot: the want is kept and the next arm builds with it.
    pub fn setModelAt(self: *DustRack, slot: usize, model: sidrig.Model) void {
        if (slot >= MAX) return;
        self.model_want[slot].store(@intCast(@intFromEnum(model)), .release);
    }

    /// XV.1 — THE SAMPLING KNOB REACHES DUST. `stepQuality` walked
    /// `SidEngine.sids[]` and nothing else for four sessions, so the
    /// cockpit's QUALITY switch said one thing while up to four DUST
    /// chips did another — the exact defect that function's own comment
    /// warns about. Rig-wide means rig-wide: this rack is the other half.
    ///
    /// ALLOCATES (the FIR rebuild, 0.344 ms a slot). Call it inside the
    /// rack-silence handshake (`hush`), never against a running render.
    /// False if any slot refused, and then the caller puts the rig back.
    pub fn setSamplingAll(self: *DustRack, sampling: engine.Sampling) bool {
        var ok = true;
        for (&self.sids) |*slot| {
            if (slot.*) |*s| ok = s.setSampling(sampling, self.sample_rate) and ok;
        }
        return ok;
    }

    /// XV — the model swap, at a span head, on the audio thread. One
    /// atomic load per armed slot per span when nothing moved.
    fn applyModels(self: *DustRack) void {
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            const sid = &(self.sids[s] orelse continue);
            // never @enumFromInt a byte from another thread (see the
            // SidEngine's twin): a bad one would panic on this thread
            const want: sidrig.Model =
                if (self.model_want[s].load(.acquire) == 1) .mos8580 else .mos6581;
            if (self.model_have[s]) |have| {
                if (have == want) continue;
            }
            sid.setModel(@enumFromInt(@intFromEnum(want)));
            self.model_have[s] = want;
        }
    }

    pub fn anyOn(self: *const DustRack) bool {
        for (self.on) |o| {
            if (o) return true;
        }
        return false;
    }

    /// Every armed slot silenced and every held value forgotten — the
    /// transport's stop, the graph's teardown, `reset_request`'s twin.
    /// Safe from the UI thread ONLY with the device stopped; the audio
    /// thread's road in is each slot's own `reset_request`.
    pub fn resetAll(self: *DustRack) void {
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            self.slots[s].silence();
            if (self.sids[s]) |*sid| sid.reset();
            self.dc[s].reset();
            // biquad ring state zeroes where its host resets (M17):
            // offline renders start deterministic, nothing rings across
            self.eq[s].resetState();
        }
    }

    /// XXIII.c THE MIXER FLUSH — the SLOT STRIPS' half. `requestReset`
    /// is the note engine's silence; this is the mixer state a slot's
    /// strip holds after it: the DC blocker and the 3-band's ring
    /// memory. Called from the graph's flush at a render span head,
    /// on the audio thread, which is why it touches no instance.
    pub fn flushStrips(self: *DustRack) void {
        for (0..MAX) |s| {
            self.dc[s].reset();
            self.eq[s].resetState();
        }
    }

    /// Ask every armed slot to silence itself at the next span head —
    /// the UI-thread-safe half (the jam's `reset_request` shape).
    pub fn requestReset(self: *DustRack) void {
        for (0..MAX) |s| self.slots[s].reset_request.store(true, .release);
    }

    /// THE SLOT SELECTOR IS THE JAM (DESIGN-DUST §6.1): the UI never
    /// touches a register, it points the slot at a patch and the audio
    /// thread picks it up on the next drain.
    pub fn selectPatch(self: *DustRack, slot: usize, patch: u8) void {
        if (slot >= MAX) return;
        self.slots[slot].pushPatch(patch);
    }

    /// Add into an interleaved stereo f32 buffer. The player calls this
    /// once per span; `out.len/2` frames. `taps` (M32) runs parallel to
    /// `out`: a slot with a dialed send writes its own placed signal
    /// there as well as into the mix. This is the rack at THE DEFAULT
    /// SONG LEVEL (XIX) — `--dust-test`, the unit tests; the player's
    /// hook calls `renderAt` with the song's own.
    pub fn render(self: *DustRack, out: []f32, taps: dsp.fx.Taps) void {
        self.renderAt(out, taps, 1.0);
    }

    /// ... at `level`, THE SONG LEVEL (XIX): IT's GV x MV, handed in per
    /// span by `Player.songLevel` and folded into GAIN at the source —
    /// before the DC blocker, the patch's own level, the strip — so
    /// everything downstream sees what the mix will. 1.0 to the bit.
    pub fn renderAt(self: *DustRack, out: []f32, taps: dsp.fx.Taps, level: f32) void {
        if (!self.enabled.load(.acquire)) return;
        // XV — THE HUSH: the UI thread is rebuilding these chips' FIR
        // tables right now. Touch nothing — no drain, no register, no
        // clock. This rack ADDS into `out`, so returning early is its
        // silence, and the player around us keeps time (the SidEngine's
        // twin comment has the whole law).
        if (self.hush.load(.acquire)) return;
        const total = out.len / 2;
        if (total == 0) return;
        // ... and the chip each slot should be on, at the span head
        // where every register write already lands (free, mid-note).
        self.applyModels();
        // the console's knobs travel by generation (M17's contract), read
        // once per call = at a span boundary = sample-accurate
        if (self.room_gen) |rg| {
            const rgen = rg.load(.acquire);
            // ... and so do the GRID's (XIII.e): one generation each,
            // one reload when either of them moves.
            const agen = if (self.auto) |a| a.gen.load(.acquire) else self.auto_seen;
            if (rgen != self.room_seen or agen != self.auto_seen) {
                self.room_seen = rgen;
                self.auto_seen = agen;
                self.loadRoom();
            }
        }
        const mute_mask = self.mute.load(.acquire);
        // XVIII — the SCOPE's armed source, read ONCE per call at the
        // span head like every other knob (off = one relaxed load)
        const pcode: u32 = if (self.probe) |pr| pr.armed() else 0;
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            if (self.trace_fn != null) self.trace_now = self.trace_base;
            self.slots[s].drain(); // the keyboard's notes, at the span head
            var sid = &(self.sids[s] orelse continue);
            const muted = (mute_mask >> @intCast(s)) & 1 == 1;
            const g = self.panGains(s);
            const centred = g[0] == 1.0 and g[1] == 1.0;
            const tap_on = taps.any and self.sending[s] and !muted;
            const probing = tapm.codeIs(pcode, .dust_slot, s);
            var done: usize = 0;
            var peak: f32 = 0;
            while (done < total) {
                // XIII.b — THE SPAN IS CUT BY THE TABLES. Everything the
                // scan engine has due lands HERE, at a span head, which
                // is what makes a register write sample-accurate (§4.5);
                // then the slot says how far it is safe to render before
                // the next step falls due, and reSID is clocked exactly
                // that far. With no table running the answer is the whole
                // block and this is the loop XIII.a shipped, sample for
                // sample.
                if (self.trace_fn != null)
                    self.trace_now = self.trace_base + @as(u64, done);
                self.slots[s].tickDue();
                // usize, explicitly: @min with a comptime bound narrows,
                // and the span arithmetic below would wrap (GOTCHAS)
                const avail: usize = @min(total - done, @as(usize, self.tmp.len));
                const n: usize = self.slots[s].nextEvent(avail);
                const f = self.ftmp[0..n];
                if (self.fmCheck(s, sid)) |st| {
                    // XXX — the FM span, a sample at a time
                    self.renderFm(s, sid, st, f, (GAIN * level) / 32768.0);
                } else {
                    sid.render(self.tmp[0..n]);
                    for (self.tmp[0..n], 0..) |smp, i|
                        f[i] = @as(f32, @floatFromInt(smp)) * ((GAIN * level) / 32768.0);
                    self.dc[s].process(f);
                }
                // XIII.e+ — THE PATCH'S OWN LEVEL, and the whole reason
                // it exists: velocity used to drive $D418's four-bit
                // nibble, which is sixteen hard DAC steps and every one
                // of them audible as a CLICK (m64, s88 — playing the
                // letter he had just ruled on). This is ours: 0..64,
                // smooth, ramped over a millisecond, and applied AFTER
                // the DC blocker so there is no offset for a moving
                // gain to turn into a thump.
                //
                // A patch at full level returns EXACTLY 1.0 and the
                // ramp is already sitting there, so the branch is not
                // taken at all — which is what keeps every render that
                // never turned it down byte-identical.
                const amp = self.slots[s].ampGain();
                if (amp != 1.0 or self.amp_ramp[s].cur != 1.0) {
                    const ramp_frames: f32 =
                        @floatFromInt(@max(self.sample_rate / 1000, 1));
                    const d = (amp - self.amp_ramp[s].cur) / ramp_frames;
                    var ag = self.amp_ramp[s].cur;
                    for (f) |*v| {
                        if (ag != amp) {
                            ag += d;
                            if ((d > 0 and ag > amp) or (d < 0 and ag < amp)) ag = amp;
                        }
                        v.* *= ag;
                    }
                    self.amp_ramp[s].cur = ag;
                }
                // THE STRIP (XIII.b+), in the chip strip's own order —
                // EQ mono, then the fader ramped per frame, both in
                // place on `f`. Every stage is born bypassed, and a
                // bypassed one does not touch a sample.
                if (self.eq[s].on) self.eq[s].processMono(f);
                if (self.fader_on[s]) {
                    const tgt = self.fader_tgt[s];
                    const ramp_frames: f32 =
                        @floatFromInt(@max(self.sample_rate / 1000, 1));
                    const d = (tgt - self.ramp[s].cur) / ramp_frames;
                    var fg = self.ramp[s].cur;
                    for (f) |*v| {
                        if (fg != tgt) {
                            fg += d;
                            if ((d > 0 and fg > tgt) or (d < 0 and fg < tgt)) fg = tgt;
                        }
                        v.* *= fg;
                    }
                    self.ramp[s].cur = fg;
                }
                // the meter is post-fader PRE-PAN: the strip you hear,
                // mono, the chip strip's own rule
                for (f) |v| peak = @max(peak, @abs(v));
                // ... and THE PROBE reads the very same samples, which
                // is the whole of the source law: what the scope draws
                // and what the strip meter says can never disagree.
                if (probing) if (self.probe) |pr| pr.ring.pushMono(f);
                const span = out[(done + 0) * 2 .. (done + n) * 2];
                if (!muted) {
                    if (centred) {
                        // the XIII.a loop, sample for sample
                        for (f, 0..) |v, i| {
                            span[i * 2] += v;
                            span[i * 2 + 1] += v;
                        }
                    } else {
                        for (f, 0..) |v, i| {
                            span[i * 2] += v * g[0];
                            span[i * 2 + 1] += v * g[1];
                        }
                    }
                }
                if (tap_on) {
                    // the placed stereo contribution, so the tap and the
                    // mix add read the same samples
                    const st = self.stmp[0 .. n * 2];
                    for (f, 0..) |v, i| {
                        st[i * 2] = v * g[0];
                        st[i * 2 + 1] = v * g[1];
                    }
                    taps.sub(done, n).addStrip(st, self.send_g[s]);
                }
                self.slots[s].advance(n);
                done += n;
            }
            const prev: f32 = @bitCast(self.peak_pub[s].load(.monotonic));
            self.peak_pub[s].store(@bitCast(@max(peak, prev)), .monotonic);
            var e3: [3]u8 = @splat(0);
            sid.env(&e3);
            self.env_pub[s].store(@max(e3[0], @max(e3[1], e3[2])), .monotonic);
            self.publishModStrip(s);
            self.publishBudget(s, total);
        }
        if (self.trace_fn != null) self.trace_base += @as(u64, total);
    }

    /// XVIII.d: the slot's live modulation, for the scope's strip. One
    /// store of each, at the meters' own point.
    fn publishModStrip(self: *DustRack, s: usize) void {
        const sl = &self.slots[s];
        self.mod_pub[s].store(dust.packModStrip(&sl.lfo, &sl.env), .monotonic);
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

    /// Roll the slot's own counters into a rate. The window is a quarter
    /// second, scaled up — long enough to be steady, short enough that
    /// turning a scan rate moves the number while your hand is still on
    /// the key.
    fn publishBudget(self: *DustRack, s: usize, frames: usize) void {
        const sl = &self.slots[s];
        self.acc_writes[s] +%= sl.blk_writes;
        self.acc_steps[s] +%= sl.blk_steps;
        self.acc_peak[s] = @max(self.acc_peak[s], sl.blk_writes);
        sl.blk_writes = 0;
        sl.blk_steps = 0;
        self.acc_frames[s] +%= @intCast(frames);
        const window = @max(self.sample_rate / 4, 1);
        if (self.acc_frames[s] < window) return;
        self.writes_pub[s].store(self.acc_writes[s] * 4, .monotonic);
        self.steps_pub[s].store(self.acc_steps[s] * 4, .monotonic);
        self.peak_writes_pub[s].store(self.acc_peak[s], .monotonic);
        self.acc_frames[s] = 0;
        self.acc_writes[s] = 0;
        self.acc_steps[s] = 0;
        self.acc_peak[s] = 0;
    }

    /// The render hook the player calls inside its spans.
    pub fn renderFn(ctx: *anyopaque, out: []f32, taps: dsp.fx.Taps, level: f32) void {
        const self: *DustRack = @ptrCast(@alignCast(ctx));
        self.renderAt(out, taps, level);
    }
};
