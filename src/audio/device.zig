//! Audio output — miniaudio device behind the C shim.
//!
//! sm_audio_callback runs on miniaudio's realtime audio thread: lock-free,
//! allocation-free, no I/O. In M0 it renders silence or a quiet test tone;
//! from M2 on, the tracker player core renders here (PCM channels + SID
//! instances on the sample-accurate event timeline — see docs/DESIGN.md).

const std = @import("std");
const c = @cImport(@cInclude("ma_shim.h"));
const player_mod = @import("../player/player.zig");
const sid_mod = @import("../sid/engine.zig");

/// Set on the main thread BEFORE start(); never changed while the device runs.
pub var active_player: ?*player_mod.Player = null;
pub var active_sid: ?*sid_mod.SidEngine = null;

pub const State = struct {
    tone_on: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    callbacks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    sample_rate: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// audio-thread only
    phase: f32 = 0,
};

pub var state: State = .{};

export fn sm_audio_callback(out: [*]f32, frame_count: u32, channels: u32) void {
    _ = state.callbacks.fetchAdd(1, .monotonic);
    _ = state.frames.fetchAdd(frame_count, .monotonic);

    const n: usize = @as(usize, frame_count) * channels;
    @memset(out[0..n], 0);

    // the tracker player and the SID engine render (add) into the buffer
    if (channels == 2) {
        if (active_player) |p| p.render(out[0..n]);
        if (active_sid) |s| s.render(out[0..n]);
    }

    // quiet A440 test tone on top (T key)
    if (state.tone_on.load(.acquire)) {
        const sr: f32 = @floatFromInt(@max(state.sample_rate.load(.monotonic), 1));
        const step: f32 = 440.0 * 2.0 * std.math.pi / sr;
        var i: u32 = 0;
        while (i < frame_count) : (i += 1) {
            const s: f32 = 0.08 * @sin(state.phase);
            state.phase += step;
            if (state.phase > 2.0 * std.math.pi) state.phase -= 2.0 * std.math.pi;
            var ch: u32 = 0;
            while (ch < channels) : (ch += 1) {
                out[@as(usize, i) * channels + ch] += s;
            }
        }
    }
}

pub fn start(sample_rate: u32) !void {
    state.sample_rate.store(sample_rate, .monotonic);
    if (c.sm_audio_start(sample_rate, 2) != 0) return error.AudioDeviceInit;
    state.sample_rate.store(c.sm_audio_sample_rate(), .monotonic);
}

pub fn stop() void {
    c.sm_audio_stop();
}

pub fn setTone(on: bool) void {
    state.tone_on.store(on, .release);
}

pub fn actualRate() u32 {
    return state.sample_rate.load(.monotonic);
}
