//! Audio output — miniaudio device behind the C shim.
//!
//! sm_audio_callback runs on miniaudio's realtime audio thread: lock-free,
//! allocation-free, no I/O. In M0 it rendered silence or a test tone;
//! from M2 on, the tracker player core renders here (PCM channels + SID
//! instances on the sample-accurate event timeline — see internal_docs/DESIGN.md).

const std = @import("std");
const c = @cImport(@cInclude("ma_shim.h"));
const player_mod = @import("../player/player.zig");
const sid_mod = @import("../sid/engine.zig");
const dsp = @import("dsp.zig");
const fx_mod = @import("fx.zig");
const dust_mod = @import("../sid/dustrack.zig"); // DUST (XIII)
const dusk_mod = @import("../sid/duskrack.zig"); // DUSK (XIV)
pub const tap = @import("tap.zig");
pub const load_mod = @import("load.zig");

/// THE CPU METER (s64): the callback times itself and publishes the
/// ratio; the UI thread reads it once a frame. See load.zig for why this
/// number and not whole-process CPU%.
pub var load: load_mod.Load = .{};

/// Set on the main thread BEFORE start(); never changed while the device runs.
pub var active_player: ?*player_mod.Player = null;
pub var active_sid: ?*sid_mod.SidEngine = null;
/// The MASTER chain (M17): runs in place on the final bus, after both
/// renderers and BEFORE the tap — so the visualizer and the master
/// meter see post-master audio. null (or a bypassed chain) = no pass
/// at all, the pre-mixer callback byte for byte.
pub var active_master: ?*dsp.MasterChain = null;
/// THE SEND FX (M32): the rack whose buses the two renderers feed. It
/// CLEARS before they run and RETURNS after them, so the wet lands in
/// the mix ahead of the master chain. null (or nothing armed) = no
/// clear, no taps, no pass — the pre-FX callback byte for byte.
pub var active_fx: ?*fx_mod.FxRack = null;
/// DUST (XIII), the PLAYER-LESS road only. In a session the synth
/// renders inside the player's spans (a note dispatched at a tick
/// boundary must be heard from that boundary's sample), so this stays
/// null there. `--dust-test` has no song and no player, and this is how
/// it reaches the device.
pub var active_dust: ?*dust_mod.DustRack = null;
/// DUSK (XIV), the same player-less road — `--dusk-test` only.
pub var active_dusk: ?*dusk_mod.DuskRack = null;

pub const State = struct {
    callbacks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    sample_rate: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// audio-thread only
    phase: f32 = 0,
};

pub var state: State = .{};

export fn sm_audio_callback(out: [*]f32, frame_count: u32, channels: u32) void {
    // the stopwatch starts before the first sample and stops after the
    // last: everything this callback costs is playback's cost, mix
    // stages and tap included (two clock reads, no locks — load.zig)
    const t0 = load.begin();
    _ = state.callbacks.fetchAdd(1, .monotonic);
    _ = state.frames.fetchAdd(frame_count, .monotonic);

    const n: usize = @as(usize, frame_count) * channels;
    @memset(out[0..n], 0);

    // the tracker player and the SID engine render (add) into the buffer
    if (channels == 2) {
        var taps = fx_mod.Taps{};
        if (active_fx) |f| {
            if (f.begin(frame_count)) taps = f.taps(0, frame_count);
        }
        if (active_player) |p| p.render(out[0..n]);
        if (active_sid) |s| s.render(out[0..n], taps);
        if (active_dust) |d| d.render(out[0..n], taps);
        if (active_dusk) |d| d.render(out[0..n], taps);
        if (active_fx) |f| f.process(out[0..n]);
        if (active_master) |m| m.process(out[0..n]);
        // final mix -> the visualizer's lock-free tap (PCM + SID alike)
        tap.master.push(out[0..n]);
    }

    load.end(t0, frame_count, state.sample_rate.load(.monotonic));
}

pub fn start(sample_rate: u32) !void {
    state.sample_rate.store(sample_rate, .monotonic);
    if (c.sm_audio_start(sample_rate, 2) != 0) return error.AudioDeviceInit;
    state.sample_rate.store(c.sm_audio_sample_rate(), .monotonic);
}

pub fn stop() void {
    c.sm_audio_stop();
}

/// Is the device actually open? (0 = not running — the shim's own answer.)
pub fn running() bool {
    return c.sm_audio_sample_rate() != 0;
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
