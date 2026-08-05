//! SID engine — reSID instances + the multispeed frame-lane scheduler.
//!
//! This is the infrastructure the whole project is named for: register
//! writes land on a sample-accurate timeline, sliced at frame-lane
//! boundaries (1x/2x/4x — 50/100/200 Hz — or any rate). Runs on the audio
//! thread next to the IT player; both add into the same stereo bus.
//!
//! M5: lanes at absolute Hz driven by a callback (the hardcoded test
//! player). M6 will drive SID instruments from tracker ticks through the
//! same Lane mechanics (tick-locked binding, per docs/DESIGN.md).

const std = @import("std");
const c = @cImport(@cInclude("sid_shim.h"));

pub const PAL_CLOCK: f64 = 985248.0;

pub const Model = enum(c_int) { mos6581 = 0, mos8580 = 1 };
pub const Sampling = enum(c_int) { fast = 0, interpolate = 1, resample = 2, resample_fast = 3 };

pub const Sid = struct {
    ptr: *c.SmSid,
    cycles_per_sample: f64,
    cycle_acc: f64 = 0,

    pub fn init(model: Model, sampling: Sampling, sample_rate: u32) !Sid {
        const p = c.sm_sid_create() orelse return error.SidCreate;
        c.sm_sid_set_model(p, @intFromEnum(model));
        if (c.sm_sid_set_sampling(p, PAL_CLOCK, @intFromEnum(sampling), @intCast(sample_rate)) != 0) {
            c.sm_sid_destroy(p);
            return error.SidSampling;
        }
        c.sm_sid_reset(p);
        return .{
            .ptr = p,
            .cycles_per_sample = PAL_CLOCK / @as(f64, @floatFromInt(sample_rate)),
        };
    }

    pub fn deinit(self: *Sid) void {
        c.sm_sid_destroy(self.ptr);
    }

    pub fn reset(self: *Sid) void {
        c.sm_sid_reset(self.ptr);
        self.cycle_acc = 0;
    }

    /// Swap the chip model in place (reSID rebinds wave/filter tables;
    /// register + envelope state carries over). NOT safe against a
    /// concurrent render — callers use the device-stopped cycle.
    pub fn setModel(self: *Sid, model: Model) void {
        c.sm_sid_set_model(self.ptr, @intFromEnum(model));
    }

    pub fn write(self: *Sid, addr: u8, value: u8) void {
        c.sm_sid_write(self.ptr, addr, value);
    }

    /// The chip's live per-voice envelope counters (0-255) — real ADSR
    /// levels for the visualizer's VU bars, not an approximation.
    pub fn env(self: *Sid, out3: *[3]u8) void {
        c.sm_sid_env(self.ptr, out3);
    }

    /// Render exactly out.len mono samples (cycle remainder carried over).
    pub fn render(self: *Sid, out: []i16) void {
        var written: usize = 0;
        while (written < out.len) {
            const need = out.len - written;
            self.cycle_acc += @as(f64, @floatFromInt(need)) * self.cycles_per_sample + 8.0;
            var cyc: c_int = @intFromFloat(self.cycle_acc);
            const before = cyc;
            const m = c.sm_sid_clock(self.ptr, &cyc, out[written..].ptr, @intCast(need));
            self.cycle_acc -= @floatFromInt(before - cyc);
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
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    gain: f32 = 0.55,
    /// Per-chip stereo placement, -100 (hard left) .. +100 (hard right).
    /// The UI writes it device-stopped alongside the model.
    pan: [MAX_SIDS]i8 = @splat(0),
    tmp: [4096]i16 = undefined,
    /// Per-CHIP, per-voice envelope counters, published after each render
    /// for the UI's VU bars (audio thread writes, UI reads). Was SID 0
    /// only — with a rig of up to four chips that left chips 2-4 reading
    /// as silent no matter how loud they played.
    env_pub: [MAX_SIDS][3]std.atomic.Value(u8) =
        @splat(@splat(std.atomic.Value(u8).init(0))),

    pub fn init(sample_rate: u32) SidEngine {
        return .{ .sample_rate = sample_rate };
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
    }

    pub fn clearSid(self: *SidEngine, idx: usize) void {
        if (idx >= MAX_SIDS) return;
        if (self.sids[idx]) |*old| old.deinit();
        self.sids[idx] = null;
    }

    /// Swap ONE chip's model — the cockpit's per-row 6581/8580 switch.
    /// Device-stopped only, like setModelAll.
    pub fn setModelAt(self: *SidEngine, idx: usize, model: Model) void {
        if (idx >= MAX_SIDS) return;
        if (self.sids[idx]) |*s| s.setModel(model);
    }

    /// Configure a frame lane at an absolute rate (e.g. 50/100/200 Hz).
    pub fn setLane(self: *SidEngine, idx: usize, hz: f64) void {
        self.lanes[idx] = .{
            .samples_per_frame = @as(f64, @floatFromInt(self.sample_rate)) / hz,
            .countdown = 0, // first frame fires immediately
            .active = true,
        };
    }

    pub fn write(self: *SidEngine, sid_idx: usize, addr: u8, value: u8) void {
        if (self.sids[sid_idx]) |*s| s.write(addr, value);
    }

    /// Swap every live SID's model (the cockpit's 6581/8580 switch).
    /// Device-stopped only — see Sid.setModel.
    pub fn setModelAll(self: *SidEngine, model: Model) void {
        for (&self.sids) |*slot| {
            if (slot.*) |*s| s.setModel(model);
        }
    }

    pub fn resetAll(self: *SidEngine) void {
        for (&self.sids) |*slot| {
            if (slot.*) |*s| s.reset();
        }
        for (&self.lanes) |*ln| ln.countdown = 0;
    }

    /// Add into an interleaved stereo f32 buffer, slicing at lane frames.
    pub fn render(self: *SidEngine, out: []f32) void {
        if (!self.enabled.load(.acquire)) {
            for (&self.env_pub) |*chip| {
                for (chip) |*e| e.store(0, .monotonic);
            }
            return;
        }
        const total = out.len / 2;
        var frame: usize = 0;
        while (frame < total) {
            // fire all due lane frames (register writes land here)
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
            self.renderSpan(out[frame * 2 .. (frame + n) * 2], n);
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

    fn renderSpan(self: *SidEngine, out: []f32, n: usize) void {
        const scale: f32 = self.gain / 32768.0;
        for (&self.sids, 0..) |*slot, ci| {
            if (slot.*) |*s| {
                s.render(self.tmp[0..n]);
                const g = self.panGains(ci);
                for (self.tmp[0..n], 0..) |smp, i| {
                    const v = @as(f32, @floatFromInt(smp)) * scale;
                    out[i * 2] += v * g[0];
                    out[i * 2 + 1] += v * g[1];
                }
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
        const p8 = self.pan[idx];
        if (p8 == 0) return .{ 1.0, 1.0 };
        const p = @as(f32, @floatFromInt(p8)) / 100.0; // -1..1
        const theta = (p + 1.0) * (std.math.pi / 4.0); // 0..pi/2
        return .{ @cos(theta) * SQRT2, @sin(theta) * SQRT2 };
    }
};
