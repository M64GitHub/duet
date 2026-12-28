//! Audio output — miniaudio device behind the C shim.
//!
//! sm_audio_callback runs on miniaudio's realtime audio thread: lock-free,
//! allocation-free, no I/O. In M0 it rendered silence or a test tone;
//! from M2 on, the tracker player core renders here (PCM channels + SID
//! instances on the sample-accurate event timeline — see internal_docs/DESIGN.md).
//!
//! XXI.a THE GRAPH IS ONE: the callback no longer knows the six stages
//! by name (player, SID, DUST, DUSK, the FX rack, the master chain —
//! the `active_*` globals of M2..M32). It drives ONE assembly, the
//! Engine (graph.zig), the same `render` the bounce drives; only the
//! CPU meter stays out here, because a clock in the callback is the
//! host's business and not the library's.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const c = @cImport(@cInclude("ma_shim.h"));
const graph = duet.graph;
pub const load_mod = @import("load.zig");
const gatem = @import("gate.zig"); // XXXV.4 THE GATE: an edit under a playing song

/// THE CPU METER (s64): the callback times itself and publishes the
/// ratio; the UI thread reads it once a frame. See load.zig for why this
/// number and not whole-process CPU%.
pub var load: load_mod.Load = .{};

/// The tracker's Engine. Set on the main thread BEFORE start(); never
/// changed while the device runs. Its graph is torn down and rebuilt
/// through the device-stopped cycle (a stopped device never calls
/// back), so the pointer itself stands for the whole session.
pub var active_engine: ?*graph.Engine = null;

/// A render thunk in place of an Engine: the four self-test roads
/// (`--sid-test`, `--dust-test`, `--dusk-test`, `--swi-test`) have no
/// song and no graph, only one rack driven by a script, and this is how
/// they reach the device. The bus arrives zeroed; the thunk ADDS.
pub const Thunk = struct {
    ctx: *anyopaque,
    render: *const fn (ctx: *anyopaque, out: []f32) void,
};
pub var active_thunk: ?Thunk = null;

pub const State = struct {
    callbacks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    sample_rate: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// audio-thread only
    phase: f32 = 0,
};

pub var state: State = .{};

/// OUR TEST TOOLS ARE HEARD BY NOBODY (s185): with `DUET_SILENT` in the
/// environment every note is rendered, metered and tapped as ever, and no sound
/// service of the machine hears of it (s189: a night of our tools, each session
/// with a real output open, and `coreaudiod` stood at 300 %). tools/ptydrive.py
/// sets it for every session a tool drives. Set before the device starts.
pub var silent = false;

/// ... and this is its device: a thread that asks for a buffer every 10 ms, evenly,
/// as a real one does. (miniaudio's null backend asks for two at a time, and an
/// edit behind the gate then meets the second one.) Late, it asks again soon,
/// never at once.
const Nobody = struct {
    const FRAMES = 480;
    var thread: ?std.Thread = null;
    var on: std.atomic.Value(bool) = .init(false);

    fn run(rate: u32) void {
        var out: [FRAMES * 2]f32 = undefined;
        const period = @as(u64, FRAMES) * std.time.ns_per_s / rate;
        var clock = std.time.Timer.start() catch return;
        var next: u64 = 0;
        while (on.load(.acquire)) {
            sm_audio_callback(&out, FRAMES, 2);
            const now = clock.read();
            next = @max(next + period, now + period / 2);
            std.Thread.sleep(next - now);
        }
    }

    fn start(rate: u32) !void {
        if (thread != null) return;
        on.store(true, .release);
        errdefer on.store(false, .release);
        thread = try std.Thread.spawn(.{}, run, .{rate});
    }

    fn stop() void {
        on.store(false, .release);
        if (thread) |th| th.join();
        thread = null;
    }
};

/// THE GATE (XXXV.4): the callback stays out of the Engine while a slot is
/// written, and the device stays open. `hold` and `letGo` are the UI's half.
pub var gate: gatem.Gate = .{};
/// ... for a test (tools/flow.py): `DUET_GATE_DEAD` and nobody ever answers.
var gate_dead = false;

/// UI thread: no callback is in the Engine from here until `letGo`. False = the
/// callback did not answer, and only a stopped device makes sure of it.
///
/// Two buffers are the usual wait. A device that STALLS is not a dead one: with
/// an overloaded coreaudiod no callback came for up to 1.7 s, and giving up on
/// it would send the song back to its start.
pub fn hold() bool {
    if (!running()) return true;
    return gate.shut(2000);
}

pub fn letGo() void {
    gate.open();
}

export fn sm_audio_callback(out: [*]f32, frame_count: u32, channels: u32) void {
    // the stopwatch starts before the first sample and stops after the
    // last: everything this callback costs is playback's cost, mix
    // stages and tap included (two clock reads, no locks — load.zig)
    const t0 = load.begin();
    _ = state.callbacks.fetchAdd(1, .monotonic);
    _ = state.frames.fetchAdd(frame_count, .monotonic);

    const n: usize = @as(usize, frame_count) * channels;
    const at = gate.enter();
    defer if (!gate_dead) gate.leave(at); // last of all: from here on nobody is in there
    if (channels == 2) {
        if (at == .shut) {
            gate.quiet(out[0..n]);
        } else if (active_engine) |e| {
            e.render(out[0..n]); // zeroes, mixes, taps — the one assembly
            gate.heard(out[0..n]);
        } else if (active_thunk) |t| {
            @memset(out[0..n], 0);
            t.render(t.ctx, out[0..n]);
        } else @memset(out[0..n], 0);
    } else @memset(out[0..n], 0);

    load.end(t0, frame_count, state.sample_rate.load(.monotonic));
}

pub fn start(sample_rate: u32) !void {
    // `DUET_NO_CARD`, for a test: a machine without a sound card (ma_shim.c)
    silent = std.process.hasEnvVarConstant("DUET_SILENT") and !std.process.hasEnvVarConstant("DUET_NO_CARD");
    gate_dead = std.process.hasEnvVarConstant("DUET_GATE_DEAD");
    gate = .{ .silent = .init(gate.silent.load(.monotonic)) }; // a stopped device answers nobody
    state.sample_rate.store(sample_rate, .monotonic);
    if (silent) return Nobody.start(sample_rate) catch error.AudioDeviceInit;
    if (c.sm_audio_start(sample_rate, 2) != 0) return error.AudioDeviceInit;
    state.sample_rate.store(c.sm_audio_sample_rate(), .monotonic);
}

pub fn stop() void {
    Nobody.stop();
    c.sm_audio_stop();
}

/// Is the device actually open? (0 = not running — the shim's own answer.)
pub fn running() bool {
    return Nobody.thread != null or c.sm_audio_sample_rate() != 0;
}

/// XV THE LIVE KNOBS — the UI thread's proof that the audio thread has
/// LEFT the racks. Waits for the callback to be entered `n` more times,
/// or gives up after `timeout_ms`; returns true if it really saw them.
///
/// WHY THE COUNT PROVES IT. `state.callbacks` is bumped as the FIRST
/// thing in the callback, and the audio thread is serial: observing it
/// reach g0+1 means the callback that owned g0 has returned. Any
/// callback that starts after the caller raised its `hush` flag reads
/// that flag as true (the store happens-before the read in real time),
/// so once one full callback has turned over, nothing is inside a rack
/// that did not agree to stay out of it. One turn is the proof; we wait
/// for two, because one extra buffer is ~5 ms and a wrong answer here
/// is a crash on somebody's audio thread.
///
/// A STOPPED DEVICE NEVER TURNS OVER, and that is not a failure: there
/// is no callback to be inside anything. The caller proceeds either way
/// — `false` only means "nobody was rendering", which is exactly when
/// mutating a chip was always safe.
pub fn awaitCallbacks(n: u64, timeout_ms: u64) bool {
    if (!running()) return false;
    const g0 = state.callbacks.load(.acquire);
    var waited: u64 = 0;
    while (waited < timeout_ms) : (waited += 1) {
        if (state.callbacks.load(.acquire) -% g0 >= n) return true;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    return false;
}


pub fn actualRate() u32 {
    return state.sample_rate.load(.monotonic);
}
