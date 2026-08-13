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
//! WHAT THE STRIP IS TODAY (XIII.a): pan-neutral, DC-blocked, metered,
//! and downstream of it the master chain like everything else. The
//! CONSOLE's SYN strips — fader, EQ, the four sends, and the `.mixer`
//! entries that save them — are the console's own job and are recorded
//! as this block's next rider; a saved knob nobody can move would be
//! worse than no knob at all.

const std = @import("std");
const dust = @import("dust.zig");
const engine = @import("engine.zig");
const sidrig = @import("rig.zig");

pub const MAX = sidrig.MAX_DUST;

/// The same normalisation `SidEngine` uses, so a SYN column and a SID
/// chip arrive at the mixer at comparable level.
const GAIN: f32 = 0.55;

/// One slot's register sink: the rack plus WHICH instance.
const Wire = struct {
    rack: *DustRack,
    slot: u8,

    fn write(ctx: *anyopaque, reg: u8, val: u8, src: dust.Src) void {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        _ = src; // XIII.f: the trace reads it; the chip never does
        if (w.rack.sids[w.slot]) |*s| s.write(reg, val);
    }
};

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

    /// Per-slot peak of the last span (post-DC, pre-master), f32 bits —
    /// the strip meter and the grid's column VU. Pure reads; the UI
    /// swaps them to zero.
    peak_pub: [MAX]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    /// Per-slot envelope level (the loudest of the three voices, 0-255)
    /// — reSID's own ADSR counters, the same source the chips' VU bars
    /// read, so a SYN column's meter is the chip's truth and not a
    /// guess.
    env_pub: [MAX]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0)),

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

    tmp: [4096]i16 = undefined,
    ftmp: [4096]f32 = undefined,

    pub fn init(sample_rate: u32) DustRack {
        var r = DustRack{ .sample_rate = sample_rate };
        for (&r.dc) |*d| d.config(sample_rate);
        return r;
    }

    /// UI thread, device stopped. Wires the slot's ring to its own
    /// instance and hands it the session's LIVE patch bank.
    pub fn arm(
        self: *DustRack,
        slot: usize,
        bank: *const [dust.PATCHES]dust.Patch,
        patch: u8,
        quality: sidrig.Quality,
    ) !void {
        if (slot >= MAX) return error.DustSlotOutOfRange;
        const p = &bank[@min(patch, dust.PATCHES - 1)];
        if (self.sids[slot]) |*old| old.deinit();
        self.sids[slot] = try engine.Sid.init(
            @enumFromInt(@intFromEnum(p.model)),
            @enumFromInt(@intFromEnum(quality)),
            self.sample_rate,
        );
        self.wires[slot] = .{ .rack = self, .slot = @intCast(slot) };
        self.slots[slot] = .{
            .bank = bank,
            .patch_idx = @min(patch, dust.PATCHES - 1),
            .write_fn = Wire.write,
            .write_ctx = &self.wires[slot],
            .model = p.model,
            // the scan engine measures its Hz against THIS rate, and its
            // per-tick/per-row modes against the clock the player
            // publishes each tick (`setClock`)
            .clock = .{ .sample_rate = @floatFromInt(@max(self.sample_rate, 1)) },
            // fixed per slot, never from a clock: THE DETERMINISM LAW
            .seed = 0x5EED_D057 ^ (@as(u32, @intCast(slot)) *% 0x9E37_79B9),
        };
        self.dc[slot].config(self.sample_rate);
        self.dc[slot].reset();
        self.on[slot] = true;
    }

    /// ... and park it: the instance goes, the column keeps its bytes.
    pub fn park(self: *DustRack, slot: usize) void {
        if (slot >= MAX) return;
        self.on[slot] = false;
        if (self.sids[slot]) |*s| s.deinit();
        self.sids[slot] = null;
        self.slots[slot] = .{};
        self.peak_pub[slot].store(0, .monotonic);
        self.env_pub[slot].store(0, .monotonic);
        self.writes_pub[slot].store(0, .monotonic);
        self.steps_pub[slot].store(0, .monotonic);
        self.peak_writes_pub[slot].store(0, .monotonic);
        self.acc_frames[slot] = 0;
        self.acc_writes[slot] = 0;
        self.acc_steps[slot] = 0;
        self.acc_peak[slot] = 0;
    }

    pub fn deinit(self: *DustRack) void {
        for (0..MAX) |s| self.park(s);
        self.enabled.store(false, .release);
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
    /// once per span; `out.len/2` frames.
    pub fn render(self: *DustRack, out: []f32) void {
        if (!self.enabled.load(.acquire)) return;
        const total = out.len / 2;
        if (total == 0) return;
        for (0..MAX) |s| {
            if (!self.on[s]) continue;
            self.slots[s].drain(); // the keyboard's notes, at the span head
            var sid = &(self.sids[s] orelse continue);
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
                self.slots[s].tickDue();
                // usize, explicitly: @min with a comptime bound narrows,
                // and the span arithmetic below would wrap (GOTCHAS)
                const room: usize = @min(total - done, @as(usize, self.tmp.len));
                const n: usize = self.slots[s].nextEvent(room);
                sid.render(self.tmp[0..n]);
                const f = self.ftmp[0..n];
                for (self.tmp[0..n], 0..) |smp, i|
                    f[i] = @as(f32, @floatFromInt(smp)) * (GAIN / 32768.0);
                self.dc[s].process(f);
                const span = out[(done + 0) * 2 .. (done + n) * 2];
                for (f, 0..) |v, i| {
                    span[i * 2] += v;
                    span[i * 2 + 1] += v;
                    peak = @max(peak, @abs(v));
                }
                self.slots[s].advance(n);
                done += n;
            }
            const prev: f32 = @bitCast(self.peak_pub[s].load(.monotonic));
            self.peak_pub[s].store(@bitCast(@max(peak, prev)), .monotonic);
            var e3: [3]u8 = @splat(0);
            sid.env(&e3);
            self.env_pub[s].store(@max(e3[0], @max(e3[1], e3[2])), .monotonic);
            self.publishBudget(s, total);
        }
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
    pub fn renderFn(ctx: *anyopaque, out: []f32) void {
        const self: *DustRack = @ptrCast(@alignCast(ctx));
        self.render(out);
    }
};
