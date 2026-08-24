//! Engine-facing SID rig: the single FrameFn dispatcher (off / jam /
//! song / hybrid, switched by an atomic — no fn-pointer swapping while
//! the audio thread runs) and the headless --swi-test script player.
//!
//! Split from swjam.zig so the pure jam/voice code stays free of the
//! engine's C imports (keeps `zig build test` free of reSID).

const std = @import("std");
const eng = @import("engine.zig");
const swjam = @import("swjam.zig");
const swplayer = @import("swplayer.zig");

/// Lane assignments: 0 = the 50 Hz jam lane, 3 = the SWM song lane at
/// fspeed x 50 Hz (lanes 1/2 are free; --sid-test configures its own).
pub const LANE_JAM: usize = 0;
pub const LANE_SONG: usize = 3;

/// Headless --swi-test driver: for each instrument in the pool, two notes
/// (base and base+12) with held gates and release tails. Deterministic.
pub const ScriptPlayer = struct {
    jam: swjam.SwJam = .{},
    frame_no: u32 = 0,
    base_note: u8 = 0x2C,
    frames_per_inst: u32 = 150, // 3 s per instrument at 50 Hz

    pub fn totalFrames(self: *const ScriptPlayer) u32 {
        return @intCast(self.jam.count() * self.frames_per_inst);
    }

    /// Play near the same audible pitch regardless of the instrument's
    /// built-in octave shift (composers do the same on the real thing).
    fn noteFor(self: *const ScriptPlayer, idx: usize, offset: u8) u8 {
        // --swi-test only ever fills the loose pool, but the script walks
        // the jam's own index space (pool then bank) so it can never see
        // half a rig (s44)
        const inst_ = self.jam.instAt(@intCast(idx)) orelse return self.base_note;
        const shift = inst_.octaveShift();
        var n: i16 = @as(i16, self.base_note) + offset - shift;
        while (n > 0x5F) n -= 12;
        while (n < 1) n += 12;
        return @intCast(n);
    }

    pub fn frameFn(ctx: *anyopaque, e: *eng.SidEngine, lane: usize) void {
        if (lane != 0) return;
        const self: *ScriptPlayer = @ptrCast(@alignCast(ctx));
        const per = self.frames_per_inst;
        const idx = self.frame_no / per;
        if (idx < self.jam.count()) {
            switch (self.frame_no % per) {
                0 => self.jam.pushNoteOn(self.noteFor(idx, 0), idx),
                60 => self.jam.pushNoteOff(self.noteFor(idx, 0)),
                75 => self.jam.pushNoteOn(self.noteFor(idx, 12), idx),
                135 => self.jam.pushNoteOff(self.noteFor(idx, 12)),
                else => {},
            }
        }
        self.jam.frame(e);
        self.frame_no += 1;
    }
};

/// The one engine FrameFn for the whole app.
pub const SidRig = struct {
    pub const Mode = enum(u8) { off = 0, jam = 2, song = 3, hybrid = 4 };

    mode: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    jam: swjam.SwJam = .{},
    /// Set before audio starts (never swapped while running).
    song: ?*swplayer.SwPlayer = null,
    /// Hybrid mode: the IT player's `playing` atomic — the song transport
    /// drives the SID from its tick spans, the rig only keeps jam alive
    /// on the 50 Hz lane while the song is stopped.
    it_playing: ?*const std.atomic.Value(bool) = null,
    /// F8/stop: a stopped player leaves the last register state on the
    /// chip — a held gate sustains its oscillator forever. The UI sets
    /// this; the audio thread clears waveform+gate on every voice of
    /// EVERY chip at the next 50 Hz frame (span-aligned, same sequence
    /// as SwPlayer's reset silence). Whoever plays next re-writes
    /// control from its own state, so nothing desyncs.
    silence_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn setMode(self: *SidRig, m: Mode) void {
        self.mode.store(@intFromEnum(m), .release);
    }
    pub fn getMode(self: *const SidRig) Mode {
        return @enumFromInt(self.mode.load(.acquire));
    }
    pub fn requestSilence(self: *SidRig) void {
        self.silence_request.store(true, .release);
    }

    pub fn frameFn(ctx: *anyopaque, e: *eng.SidEngine, lane: usize) void {
        const self: *SidRig = @ptrCast(@alignCast(ctx));
        if (lane == LANE_JAM and self.silence_request.swap(false, .acq_rel)) {
            // EVERY chip, not just the first (session 19): a rig holds up
            // to four, and F8 that silences one of them is not a stop —
            // m64's instrument with no gate-off in its WF table kept
            // playing on SID 2 forever. A write to a parked slot is a
            // no-op in the engine, so a 1SID render is unchanged.
            for (0..eng.MAX_SIDS) |c| {
                var v: u8 = 0;
                while (v < 3) : (v += 1) e.write(c, v * 7 + 4, 0); // wave+gate off
            }
        }
        switch (self.getMode()) {
            .off => {},
            .jam => if (lane == LANE_JAM) self.jam.frame(e),
            .song => {
                // song lane drives the transport; the 50 Hz lane keeps
                // jam alive while the song is paused (discarding queued
                // jam events while it plays, so they don't replay stale)
                if (lane == LANE_SONG) {
                    if (self.song) |p| p.playerCall(e);
                } else if (lane == LANE_JAM) {
                    const song_playing = if (self.song) |p|
                        p.playing.load(.acquire)
                    else
                        false;
                    if (song_playing) {
                        self.jam.discardPending();
                    } else {
                        self.jam.frame(e);
                    }
                }
            },
            .hybrid => {
                // register writes + audio come from the IT player's tick
                // spans (player.sidTick / mixSpan); only jam lives here
                if (lane == LANE_JAM) {
                    const song_playing = if (self.it_playing) |a|
                        a.load(.acquire)
                    else
                        false;
                    if (song_playing) {
                        self.jam.discardPending();
                    } else {
                        self.jam.frame(e);
                    }
                }
            },
        }
    }
};
