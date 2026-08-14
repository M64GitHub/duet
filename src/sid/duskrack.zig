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
//! tick boundary is heard from that boundary's sample. Letter a renders
//! PAN-NEUTRAL into the bus (the XIII.a shape) — the eight console
//! strips are XIV.b+'s, and a knob saved that nobody can move would be
//! worse than no knob at all.
//!
//! BORN UNARMED. Nothing here allocates per note, renders or arrives
//! until a slot is armed; a session with no slot on is byte-for-byte
//! the session DUET had before the synth existed.

const std = @import("std");
const dusk = @import("dusk.zig");
const sidrig = @import("rig.zig");
const itf = @import("../it/format.zig");
const dsp = @import("../audio/dsp.zig");

pub const MAX = sidrig.MAX_DUSK;

/// The mixer normalisation: a full-level DUSK voice arrives at the bus
/// at a level comparable to one reSID's (dust-test peaks 0.373; one
/// voice of the built-in saw at this gain reads in the same third).
const GAIN: f32 = 0.30;

pub const DuskRack = struct {
    sample_rate: u32,
    /// The session allocator, used ONLY on the device-stopped road
    /// (`buildSets` / `deinit`).
    a: std.mem.Allocator,

    /// The pure per-slot state. The PLAYER points straight at these and
    /// the UI pushes notes into their rings — dust's contract, one
    /// synth over.
    slots: [MAX]dusk.Slot = @splat(.{}),
    dc: [MAX]dusk.DcBlock = @splat(.{}),
    on: [MAX]bool = @splat(false),
    /// Nothing renders until this is true — the SidEngine's own switch.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// THE FRAME MEMORY. `sets[i]` is what K(i+1) plays; `storage[i]`
    /// is the owned conversion behind it (null = the built-in or an
    /// empty S##). The built-in table is generated once per rack.
    sets: [dusk.PATCHES]dusk.FrameSet = @splat(.{}),
    storage: [dusk.PATCHES]?[]f32 = @splat(null),
    builtin: []f32 = &.{},

    /// Per-slot MUTE, bit per slot — composed by the UI (glance + solo)
    /// and used by the stem renders TODAY (a synth with no stem row yet
    /// must not ride inside every other stem — the XIII.b+ lesson taken
    /// at letter a). A muted slot still renders and advances; only the
    /// arrival is dropped, so unmuting is a continuation.
    mute: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// Per-slot peak of the last span (post-DC, pre-bus) — the grid's
    /// column VU and the coming strip meter. f32 bits; the UI swaps to 0.
    peak_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),

    scratch: [4096]f32 = undefined,

    pub fn init(sample_rate: u32, a: std.mem.Allocator) DuskRack {
        var r = DuskRack{ .sample_rate = sample_rate, .a = a };
        for (&r.dc) |*d| d.config(sample_rate);
        return r;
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

    /// DEVICE-STOPPED ONLY: rebuild every K##'s frames from the bank
    /// and the IT sample bank. Called wherever the graph is built or a
    /// patch's `sample`/`frame_len` changed — the whole address space
    /// every time (the s58 graph-gate law: a gate may only test facts
    /// that cannot change without a rebuild, so there is no gate).
    /// Sounding instances hold copies of the OLD descriptors, which is
    /// why every road here also resets the slots.
    pub fn buildSets(self: *DuskRack, bank: *const [dusk.PATCHES]dusk.Patch, samples: []const itf.Sample) void {
        for (0..dusk.PATCHES) |i| {
            if (self.storage[i]) |s| self.a.free(s);
            self.storage[i] = null;
            self.sets[i] = .{};
            const p = &bank[i];
            if (p.engine != dusk.ENGINE_DUSK_V1) continue; // LEFT ALONE
            if (p.sample == 0) {
                self.sets[i] = self.builtinSet();
                continue;
            }
            const si = @as(usize, p.sample - 1);
            if (si >= samples.len) continue; // an absent S##: silence, the face says why
            const smp = &samples[si];
            if (smp.data.len == 0 or smp.length == 0) continue;
            const flen = @as(u32, std.math.clamp(p.frame_len, dusk.FRAME_LEN_MIN, dusk.FRAME_LEN_MAX));
            const frames = smp.length / flen; // floored; the tail is ignored
            if (frames == 0) continue;
            // XIV.b: level 0 at the head, the band-limited mips behind it
            const levels = dusk.mipLevels(flen);
            const total = dusk.mipTotalLen(frames, flen, levels);
            const buf = self.a.alloc(f32, total) catch continue;
            const ch = @max(@as(usize, smp.channels), 1);
            for (buf[0 .. @as(usize, frames) * flen], 0..) |*v, k| {
                // mono-ize on the way in: frames are waveforms, not mixes
                var acc: i32 = 0;
                for (0..ch) |c| acc += smp.data[k * ch + c];
                v.* = @as(f32, @floatFromInt(acc)) / (32768.0 * @as(f32, @floatFromInt(ch)));
            }
            dusk.buildMips(buf, frames, flen, levels);
            self.storage[i] = buf;
            self.sets[i] = .{ .data = buf, .frame_len = flen, .frames = frames, .levels = levels };
        }
        // the old descriptors may be freed: no instance survives a rebuild
        for (&self.slots) |*s| s.silence();
    }

    /// UI thread, device stopped: wire a slot to the LIVE bank and the
    /// rack's frame sets.
    pub fn arm(self: *DuskRack, slot: usize, bank: *const [dusk.PATCHES]dusk.Patch, patch: u8) !void {
        if (slot >= MAX) return error.DuskSlotOutOfRange;
        self.slots[slot] = .{
            .bank = bank,
            .sets = &self.sets,
            .patch_idx = @min(patch, dusk.PATCHES - 1),
            .sample_rate = @floatFromInt(@max(self.sample_rate, 1)),
            // fixed per slot, never from a clock: THE DETERMINISM LAW
            .seed = 0x5EED_D05C ^ (@as(u32, @intCast(slot)) *% 0x9E37_79B9),
        };
        self.dc[slot].config(self.sample_rate);
        self.dc[slot].reset();
        self.on[slot] = true;
    }

    /// ... and park it: the pool goes, the column keeps its bytes.
    pub fn park(self: *DuskRack, slot: usize) void {
        if (slot >= MAX) return;
        self.on[slot] = false;
        self.slots[slot] = .{};
        self.peak_pub[slot].store(0, .monotonic);
    }

    pub fn deinit(self: *DuskRack) void {
        for (0..MAX) |s| self.park(s);
        for (&self.storage) |*st| {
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
            self.dc[s].reset();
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
    /// once per span. Letter a is pan-neutral (L = R); `taps` rides for
    /// signature parity with the chips and DUST, and XIV.b+'s strips
    /// will start using it.
    pub fn render(self: *DuskRack, out: []f32, taps: dsp.fx.Taps) void {
        _ = taps;
        if (!self.enabled.load(.acquire)) return;
        const total = out.len / 2;
        if (total == 0) return;
        const mute_mask = self.mute.load(.acquire);
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            self.slots[s].drain(); // the keyboard's notes, at the span head
            const muted = (mute_mask >> @intCast(s)) & 1 == 1;
            var done: usize = 0;
            var peak: f32 = 0;
            while (done < total) {
                const n: usize = @min(total - done, @as(usize, self.scratch.len));
                const f = self.scratch[0..n];
                @memset(f, 0);
                self.slots[s].render(f);
                self.dc[s].process(f);
                const span = out[(done + 0) * 2 .. (done + n) * 2];
                if (!muted) {
                    for (f, 0..) |v, i| {
                        const g = v * GAIN;
                        peak = @max(peak, @abs(g));
                        span[i * 2] += g;
                        span[i * 2 + 1] += g;
                    }
                } else {
                    for (f) |v| peak = @max(peak, @abs(v * GAIN));
                }
                done += n;
            }
            const prev: f32 = @bitCast(self.peak_pub[s].load(.monotonic));
            self.peak_pub[s].store(@bitCast(@max(peak, prev)), .monotonic);
        }
    }

    /// The render hook the player calls inside its spans.
    pub fn renderFn(ctx: *anyopaque, out: []f32, taps: dsp.fx.Taps) void {
        const self: *DuskRack = @ptrCast(@alignCast(ctx));
        self.render(out, taps);
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "duskrack: buildSets converts an S## (mono-ized, floored, tail dropped)" {
    var rack = DuskRack.init(44100, t.allocator);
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

test "duskrack: a rebuild resets the pools (no instance survives a set swap)" {
    var rack = DuskRack.init(44100, t.allocator);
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
