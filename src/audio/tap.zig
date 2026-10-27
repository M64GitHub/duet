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
//!
//! XXI.a: NO PROCESS GLOBALS. The master ring and the probe used to be
//! three `pub var`s the callback and every renderer reached for by name;
//! they are a `Feed` now — one per Engine (graph.zig), handed to each
//! renderer as a pointer (`wireProbe`) — so two Engines in one process
//! never share a ring. The pure helpers (`probeCode`, `codeIs`,
//! `probeIndexOf`) stay module-level: they decode a word, not a place.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32

/// Ring capacity in stereo frames (power of two; ~170 ms at 48 kHz —
/// enough for a full scope sweep + FFT window with slack). A
/// compile-time size since XXIX.B5 (`src/options.zig`
/// `tap_ring_frames`): 8,192 unless the build chooses, and each of
/// the feed's two rings is this big.
pub const RING_FRAMES: usize = @import("../options.zig").tap_ring_frames;

pub const Tap = struct {
    buf: [RING_FRAMES * 2]f32 = @splat(0),
    /// Total frames ever written (monotonic; ring index = pos % RING_FRAMES).
    wpos: atomic64.Value(u64) = atomic64.Value(u64).init(0),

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

    /// Audio thread: append a MONO span — both lanes take the same
    /// sample. The chips are mono sources (a SID is one DAC, a DUST
    /// slot is one chip) and their pan belongs to the room, not to the
    /// probe: the scope shows the strip, not the placement.
    pub fn pushMono(self: *Tap, mono: []const f32) void {
        var p: usize = @intCast(self.wpos.load(.monotonic) % RING_FRAMES);
        for (mono) |v| {
            self.buf[p * 2] = v;
            self.buf[p * 2 + 1] = v;
            p = (p + 1) & (RING_FRAMES - 1);
        }
        _ = self.wpos.fetchAdd(@intCast(mono.len), .release);
    }

    /// Audio thread: append a SPLIT stereo pair (DUSK renders its two
    /// sides into separate buffers — XIV.b+'s strip pair).
    pub fn pushPair(self: *Tap, l: []const f32, r: []const f32) void {
        var p: usize = @intCast(self.wpos.load(.monotonic) % RING_FRAMES);
        for (l, r) |vl, vr| {
            self.buf[p * 2] = vl;
            self.buf[p * 2 + 1] = vr;
            p = (p + 1) & (RING_FRAMES - 1);
        }
        _ = self.wpos.fetchAdd(@intCast(l.len), .release);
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

    /// `copyLatest`, with a FLOOR: frames written before `floor` are
    /// zeroed instead of shown. The probe is re-pointed at a new source
    /// while the old one's tail is still in the ring — this is how the
    /// panel switches sources without a frame of the previous
    /// instrument's waveform (the UI records the floor when it arms).
    pub fn copyLatestSince(self: *const Tap, dst: []f32, floor: u64) void {
        self.copyLatest(dst);
        const want: u64 = dst.len / 2;
        const total = self.wpos.load(.acquire);
        const fresh = total -| floor;
        if (fresh >= want) return;
        const stale: usize = @intCast(want - fresh);
        @memset(dst[0 .. stale * 2], 0);
    }
};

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

// ------------------------------------------------------------ THE PROBE
//
// XVIII THE SCOPE. The master tap above is the whole mix; the SCOPE
// panel wants ONE source alone — the D## slot you are dialing, the
// chip your .swi is jamming on, the channel under the cursor. So there
// is a SECOND ring, and exactly one source may fill it: the one the
// panel names.
//
// THE SOURCE LAW (internal_docs/SETTLED.md): the probe taps a source WHERE IT
// EXISTS ALONE — post its own strip, pre the room. That is the same
// point every strip meter is already scanned at, which is why each
// renderer needs three lines and not a new signal path, and why the
// scope and the meter can never disagree about a level.
//
// COST WHEN NOBODY IS LOOKING: one relaxed load per render call, next
// to the mute-mask read that is already there. `off` is the born state
// and the UI disarms on the way out of the panel.

/// What may fill `probe`. The index means: the CHANNEL for `it_chan`,
/// the CHIP for `sid_chip`, the SLOT for `dust_slot`/`dusk_slot`, and
/// nothing at all for `pcm_jam` (the keyboard's PCM voices have no
/// channel of their own — player.zig's JAM_HOST).
pub const ProbeKind = enum(u8) {
    off = 0,
    pcm_jam = 1,
    it_chan = 2,
    sid_chip = 3,
    dust_slot = 4,
    dusk_slot = 5,
};

/// THE PROBE: the armed source (packed `kind << 8 | index`; 0 = off,
/// and off is a whole state: nothing pushes, nothing copies, nothing
/// draws) beside the scope's own ring — same lock-free contract as the
/// master tap. The UI thread arms it, every renderer that holds a
/// pointer to it reads the word once per span.
pub const Probe = struct {
    src: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    ring: Tap = .{},

    /// Audio thread: the armed source word — read ONCE per render call,
    /// then ask `codeIs` about each of your slots/chips/channels.
    pub inline fn armed(self: *const Probe) u32 {
        return self.src.load(.monotonic);
    }

    /// UI thread: point the probe at a source. Returns the ring position
    /// it was armed at — everything older than that belongs to whatever
    /// was armed before, and `copyLatestSince` refuses to show it.
    pub fn arm(self: *Probe, kind: ProbeKind, idx: usize) u64 {
        self.src.store(probeCode(kind, idx), .release);
        return self.ring.wpos.load(.acquire);
    }

    pub fn disarm(self: *Probe) void {
        self.src.store(0, .release);
    }
};

/// What an Engine feeds and the UI reads: the master ring (the
/// visualizer, the master meter, the beat pulse) and the SCOPE's probe.
pub const Feed = struct {
    master: Tap = .{},
    probe: Probe = .{},
};

pub inline fn probeCode(kind: ProbeKind, idx: usize) u32 {
    return (@as(u32, @intFromEnum(kind)) << 8) | @as(u32, @intCast(idx & 0xFF));
}

/// Audio thread: with the word read once per render call, ask this
/// about each of your slots/chips/channels — no repeated loads in the
/// span loop.
pub inline fn codeIs(code: u32, kind: ProbeKind, idx: usize) bool {
    return code != 0 and code == probeCode(kind, idx);
}

/// The armed source's INDEX if it is of this kind, else null (the
/// PCM side asks "which channel?" and must not confuse channel 0 with
/// nothing armed).
pub inline fn probeIndexOf(code: u32, kind: ProbeKind) ?usize {
    if (code == 0 or code >> 8 != @intFromEnum(kind)) return null;
    return @as(usize, code & 0xFF);
}

test "probe: the armed word names exactly one source" {
    var pr = Probe{};
    try std.testing.expectEqual(@as(u32, 0), pr.armed());
    try std.testing.expect(!codeIs(pr.armed(), .dust_slot, 0));
    _ = pr.arm(.dust_slot, 2);
    const code = pr.armed();
    try std.testing.expect(codeIs(code, .dust_slot, 2));
    try std.testing.expect(!codeIs(code, .dust_slot, 1));
    try std.testing.expect(!codeIs(code, .dusk_slot, 2));
    // slot 0 of a kind is a REAL source, never "off" — the kind is in
    // the high byte precisely so index 0 stays addressable
    _ = pr.arm(.dusk_slot, 0);
    try std.testing.expect(codeIs(pr.armed(), .dusk_slot, 0));
    pr.disarm();
    try std.testing.expect(!codeIs(pr.armed(), .dusk_slot, 0));
    // ... and two probes are two: arming one says nothing about the other
    var other = Probe{};
    _ = pr.arm(.sid_chip, 1);
    try std.testing.expectEqual(@as(u32, 0), other.armed());
}

test "probe: mono and pair pushes land in both lanes" {
    var t: Tap = .{};
    const mono = [_]f32{ 0.25, -0.5 };
    t.pushMono(&mono);
    var out: [4]f32 = undefined;
    t.copyLatest(&out);
    try std.testing.expectEqual(@as(f32, 0.25), out[0]);
    try std.testing.expectEqual(@as(f32, 0.25), out[1]);
    try std.testing.expectEqual(@as(f32, -0.5), out[2]);
    try std.testing.expectEqual(@as(f32, -0.5), out[3]);
    var t2: Tap = .{};
    t2.pushPair(&[_]f32{ 1.0, 0.5 }, &[_]f32{ -1.0, -0.5 });
    t2.copyLatest(&out);
    try std.testing.expectEqual(@as(f32, 1.0), out[0]);
    try std.testing.expectEqual(@as(f32, -1.0), out[1]);
    try std.testing.expectEqual(@as(f32, -0.5), out[3]);
}

test "probe: the arm floor hides the previous source's tail" {
    var t: Tap = .{};
    t.pushMono(&[_]f32{ 0.5, 0.5, 0.5, 0.5 }); // the OLD source
    const floor = t.wpos.load(.acquire);
    t.pushMono(&[_]f32{ 0.25, 0.25 }); // the new one, two frames in
    var out: [8]f32 = undefined; // 4 frames
    t.copyLatestSince(&out, floor);
    // the two stale frames read as silence, the two fresh ones survive
    try std.testing.expectEqual(@as(f32, 0), out[0]);
    try std.testing.expectEqual(@as(f32, 0), out[3]);
    try std.testing.expectEqual(@as(f32, 0.25), out[4]);
    try std.testing.expectEqual(@as(f32, 0.25), out[7]);
    // once the ring has run past the floor, nothing is hidden
    t.pushMono(&[_]f32{ 0.75, 0.75, 0.75, 0.75 });
    t.copyLatestSince(&out, floor);
    for (out) |v| try std.testing.expectEqual(@as(f32, 0.75), v);
}
