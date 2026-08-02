//! Master-mix tap — a lock-free ring the audio callback copies its final
//! stereo mix into, so the UI (visualizer screen) can read waveforms and
//! levels without touching player/SID state. By the time audio leaves the
//! callback, PCM channels and reSID output are the same interleaved f32
//! stream — one tap covers everything.
//!
//! Threading: single producer (audio callback), single reader (UI frame
//! loop). The write head is an atomic frame counter; the buffer itself is
//! read racily — a torn float at the seam is one cosmetic pixel for one
//! frame, never unsafety. No locks, no allocations (audio-thread rules).

const std = @import("std");

/// Ring capacity in stereo frames (power of two; ~170 ms at 48 kHz —
/// enough for a full scope sweep + FFT window with slack).
pub const RING_FRAMES: usize = 8192;

pub const Tap = struct {
    buf: [RING_FRAMES * 2]f32 = @splat(0),
    /// Total frames ever written (monotonic; ring index = pos % RING_FRAMES).
    wpos: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    /// Audio thread: append an interleaved stereo span.
    pub fn push(self: *Tap, interleaved: []const f32) void {
        const frames = interleaved.len / 2;
        var p: usize = @intCast(self.wpos.load(.monotonic) % RING_FRAMES);
        var i: usize = 0;
        while (i < frames) : (i += 1) {
            self.buf[p * 2] = interleaved[i * 2];
            self.buf[p * 2 + 1] = interleaved[i * 2 + 1];
            p = (p + 1) & (RING_FRAMES - 1);
        }
        _ = self.wpos.fetchAdd(@intCast(frames), .release);
    }

    /// UI thread: copy the latest dst.len/2 frames (interleaved), ending at
    /// the write head. Zero-fills the front if less has been written yet.
    pub fn copyLatest(self: *const Tap, dst: []f32) void {
        const want: u64 = dst.len / 2;
        const total = self.wpos.load(.acquire);
        const have = @min(total, want);
        const lead: usize = @intCast(want - have); // frames to zero-fill
        @memset(dst[0 .. lead * 2], 0);
        var src: usize = @intCast((total - have) % RING_FRAMES);
        var i: usize = lead;
        while (i < want) : (i += 1) {
            dst[i * 2] = self.buf[src * 2];
            dst[i * 2 + 1] = self.buf[src * 2 + 1];
            src = (src + 1) & (RING_FRAMES - 1);
        }
    }
};

/// The one global tap the callback feeds (UI reads it directly).
pub var master: Tap = .{};

test "tap round-trips the latest window with wraparound" {
    var t: Tap = .{};
    // push 3 rings' worth of an identifiable ramp
    var chunk: [256]f32 = undefined;
    var n: usize = 0;
    while (n < RING_FRAMES * 3) {
        for (0..128) |k| {
            const v: f32 = @floatFromInt(n + k);
            chunk[k * 2] = v;
            chunk[k * 2 + 1] = -v;
        }
        t.push(&chunk);
        n += 128;
    }
    var out: [64]f32 = undefined;
    t.copyLatest(&out);
    // latest 32 frames = ramp end
    const first: f32 = @floatFromInt(RING_FRAMES * 3 - 32);
    try std.testing.expectEqual(first, out[0]);
    try std.testing.expectEqual(-first, out[1]);
    const last: f32 = @floatFromInt(RING_FRAMES * 3 - 1);
    try std.testing.expectEqual(last, out[62]);
}

test "tap zero-fills when the ring is young" {
    var t: Tap = .{};
    var two = [_]f32{ 0.5, -0.5, 0.25, -0.25 };
    t.push(&two);
    var out: [8]f32 = undefined;
    t.copyLatest(&out);
    try std.testing.expectEqual(@as(f32, 0), out[0]);
    try std.testing.expectEqual(@as(f32, 0), out[3]);
    try std.testing.expectEqual(@as(f32, 0.5), out[4]);
    try std.testing.expectEqual(@as(f32, -0.25), out[7]);
}
