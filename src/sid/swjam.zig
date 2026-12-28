//! Jam mode — play SID-Wizard instruments live from the keyboard.
//!
//! UI thread pushes note events into a lock-free SPSC ring; the audio
//! thread drains it at 50 Hz lane boundaries and drives a SwChip with the
//! authentic note pipeline: hard restart fires `hr_timer` frames before
//! the note start, exactly like the player's tick 0/1/2 spread (during
//! those frames only the old note's WF table runs — NORMAL player rules).
//!
//! Also home of ScriptPlayer (--swi-test): a deterministic headless jam
//! sequence over a set of instruments, for WAV renders and regression.

const std = @import("std");
const ins = @import("swinst.zig");
const swv = @import("swvoice.zig");
const swmod = @import("swmod.zig");

/// Register sink for any engine-shaped type (`write(sid, addr, val)`).
/// Writes land sample-accurate at the current lane boundary.
fn SinkFor(comptime E: type) type {
    return struct {
        e: *E,
        sid: usize,
        pub inline fn vwrite(self: *const @This(), voice: u8, reg: u8, val: u8) void {
            self.e.write(self.sid, voice * 7 + reg, val);
        }
        pub inline fn write(self: *const @This(), reg: u8, val: u8) void {
            self.e.write(self.sid, reg, val);
        }
    };
}

// ------------------------------------------------------------- commands

pub const CmdKind = enum(u8) { note_on = 1, note_off = 2, all_off = 3 };

/// AUDITION (file dialog, SPACE): a .swi that is NOT in the pool, played
/// from a single preview slot the UI refills. The pool is a slice shared
/// with the audio thread — it cannot grow while the device runs, so the
/// slot is a fixed field instead, addressed by this instrument index.
pub const PREVIEW_IDX: u16 = 0xFFFF;
/// Previews always take the LAST jam voice: refilling the slot then only
/// ever races the note that voice is already hard-restarting away (whose
/// tables are read for at most 2 muted frames, in bounds by .swi design).
pub const PREVIEW_VOICE: u8 = 2;

pub fn cmdNoteOn(note: u8, inst_idx: u16) u32 {
    return (@as(u32, @intFromEnum(CmdKind.note_on)) << 24) |
        (@as(u32, inst_idx) << 8) | note;
}
pub fn cmdNoteOff(note: u8) u32 {
    return (@as(u32, @intFromEnum(CmdKind.note_off)) << 24) | note;
}
pub fn cmdAllOff() u32 {
    return @as(u32, @intFromEnum(CmdKind.all_off)) << 24;
}

/// Lock-free single-producer (UI) single-consumer (audio) ring.
const Ring = struct {
    const CAP = 32;
    buf: [CAP]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0), // consumer
    tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0), // producer

    fn push(self: *Ring, v: u32) bool {
        const t = self.tail.load(.monotonic);
        const h = self.head.load(.acquire);
        if (t -% h >= CAP) return false; // full: drop (jam events are best-effort)
        self.buf[t % CAP].store(v, .monotonic);
        self.tail.store(t +% 1, .release);
        return true;
    }

    fn pop(self: *Ring) ?u32 {
        const h = self.head.load(.monotonic);
        const t = self.tail.load(.acquire);
        if (h == t) return null;
        const v = self.buf[h % CAP].load(.monotonic);
        self.head.store(h +% 1, .release);
        return v;
    }
};

// ------------------------------------------------------------------ jam

const Pending = struct {
    note: u8,
    inst_idx: u16,
    countdown: u8, // frames until note start
    fresh: bool, // HR/immediate-start not applied yet
    staccato: bool, // chain fully skipped during the HR phase
};

pub const SwJam = struct {
    chip: swv.SwChip = .{},
    /// LIVE chord source (s37 follow-up): the session's table (duet)
    /// or the module's (co-play/SWM) — re-read each frame. Both
    /// backing buffers are immortal (inline in the heap Session /
    /// capacity-backed in the module), so a torn slice read is one of
    /// the two valid lengths: the swplayer argument. Null = the bare
    /// single-return default (a lone .swi audition).
    chords_src: ?*const []u8 = null,
    chord_bases_src: ?*const [swmod.MAX_CHORDS]u8 = null,
    /// THE IMPORT's audition (s45): the picker previews a FOREIGN
    /// instrument, whose chord number names the SOURCE module's table,
    /// not ours — so a $7F arp would run whatever OUR chord n happens
    /// to be, which is exactly the thing you opened the picker to
    /// judge. This table overrides `chords_src` while the picker is up.
    ///
    /// BY VALUE, on purpose: a pointer into the source module would put
    /// the audio thread's cached slice in a lifetime race with the
    /// popup's ESC (the s36 segfault's family, the s44 rule's other
    /// half). Living inside SwJam, the buffer is as immortal as the rig.
    /// The picker is modal, so nothing else is jamming while it stands.
    preview_chords: [swmod.CHORDS_CAP]u8 = @splat(0x7E),
    preview_chord_len: usize = 0,
    preview_chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    /// UI-written, audio-read: the buffer is filled BEFORE this goes
    /// true and the flag falls before it is refilled, so no frame ever
    /// reads a half-written table.
    preview_chords_on: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The loose .swi pool (S##). Shared read-only with the UI thread —
    /// and NOT immutable: the pool array reallocates on every
    /// add/delete/load. Every such mutation rides the device-stopped
    /// cycle, and teardownGraph stores `reset_request` so the voices'
    /// captured `*const SwInstrument` pointers are cleared before the
    /// next frame renders (a ringing tail through a freed array was the
    /// s36 segfault).
    pool: []const ins.SwInstrument = &.{},
    /// The SWM's OWN instrument bank (W##) — the module's live array,
    /// same contract as `pool`, addressed straight after it: a jam
    /// index walks the rack's order, every S## and then every W##.
    ///
    /// s44: these two used to reach the jam CONCATENATED into one
    /// allocation, copied once per graph build — so jamming a W##
    /// played the bytes it had when the .swm loaded, forever, while the
    /// song played the edits. THE BYTES ARE THE TRUTH (swiedit.zig):
    /// two live slices, no snapshot for an edit to fall behind.
    bank: []const ins.SwInstrument = &.{},
    /// The audition slot (see PREVIEW_IDX): UI-written, audio-read.
    preview: ins.SwInstrument = std.mem.zeroes(ins.SwInstrument),
    ring: Ring = .{},
    note_voice: [128]u8 = @splat(0), // note -> voice+1 (0 = none)
    next_voice: u8 = 0,
    pending: [3]?Pending = @splat(null),
    /// UI sets this when (re)entering jam mode; the audio thread resets
    /// chip state and silences stale voice registers at the next frame.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// How many instruments a jam index may name: the pool, then the
    /// bank. The rack's own order (hud.State.insCount past sidBase).
    pub fn count(self: *const SwJam) usize {
        return self.pool.len + self.bank.len;
    }

    /// NOBODY RENDERS (XXXV.4): two slots changed places, by their jam index
    /// (the pool, then the bank); the keyboard's notes go with their own.
    pub fn renumber(self: *SwJam, a: usize, b: usize) void {
        const x = self.instAt(@intCast(a)) orelse return;
        const y = self.instAt(@intCast(b)) orelse return;
        self.chip.repoint(x, y);
        for (&self.pending) |*p| if (p.*) |*n| {
            if (n.inst_idx == a) n.inst_idx = @intCast(b) else if (n.inst_idx == b) n.inst_idx = @intCast(a);
        };
    }

    // ---- UI-thread producers ----
    pub fn pushNoteOn(self: *SwJam, note: u8, inst_idx: usize) void {
        if (note == 0 or note > 0x5F) return;
        if (inst_idx >= self.count() or inst_idx > 0xFFFF) return;
        _ = self.ring.push(cmdNoteOn(note, @intCast(inst_idx)));
    }
    /// Lend the audition a foreign chord table (THE IMPORT's picker).
    /// Bytes first, flag last — the audio thread reads them the other
    /// way round.
    pub fn setPreviewChords(self: *SwJam, chords: []const u8) void {
        self.preview_chords_on.store(false, .release);
        const n = @min(chords.len, self.preview_chords.len);
        @memcpy(self.preview_chords[0..n], chords[0..n]);
        self.preview_chord_len = n;
        swmod.computeChordBases(self.preview_chords[0..n], &self.preview_chord_bases);
        self.preview_chords_on.store(true, .release);
    }

    /// ... and take it back (the popup closed). The session's own table
    /// is the live source again from the next frame.
    pub fn clearPreviewChords(self: *SwJam) void {
        self.preview_chords_on.store(false, .release);
    }

    /// Play the preview slot (fill `preview` FIRST — same thread, so the
    /// write is visible before the audio thread sees the queued note).
    pub fn pushPreviewOn(self: *SwJam, note: u8) void {
        if (note == 0 or note > 0x5F) return;
        _ = self.ring.push(cmdNoteOn(note, PREVIEW_IDX));
    }
    pub fn pushNoteOff(self: *SwJam, note: u8) void {
        _ = self.ring.push(cmdNoteOff(note & 0x7F));
    }
    pub fn pushAllOff(self: *SwJam) void {
        _ = self.ring.push(cmdAllOff());
    }

    /// Audio-thread: drop queued events without playing them (used while
    /// the song transport owns the voices).
    pub fn discardPending(self: *SwJam) void {
        while (self.ring.pop()) |_| {}
    }

    // ---- audio-thread consumer ----

    /// One 50 Hz frame. `e` is anything engine-shaped (write(sid,addr,val)).
    pub fn frame(self: *SwJam, e: anytype) void {
        // the chord table is LIVE (s37): re-read the source slice each
        // frame — the backing buffer never moves, so auditioning hears
        // an edit the same frame it lands. THE IMPORT's picker (s45)
        // lends its own table for as long as it stands, so a foreign
        // instrument auditions with the chord it was written against.
        if (self.preview_chords_on.load(.acquire)) {
            self.chip.chords = self.preview_chords[0..self.preview_chord_len];
            self.chip.chord_bases = &self.preview_chord_bases;
        } else if (self.chords_src) |cs| {
            self.chip.chords = cs.*;
            if (self.chord_bases_src) |bs| self.chip.chord_bases = bs;
        }
        const sink = SinkFor(std.meta.Child(@TypeOf(e))){ .e = e, .sid = 0 };
        if (self.reset_request.swap(false, .acq_rel)) {
            self.chip = .{};
            self.pending = @splat(null);
            @memset(&self.note_voice, 0);
            self.next_voice = 0;
            // the ring is part of the old world too (s41): a queued
            // note-on carries an index push-validated against the pool
            // BEFORE the swap — one input batch can hold the push and
            // the whole device-stopped cycle, and after a delete's
            // shrink that index is past the new pool's end. Stale
            // intents are voided with the pointers, never applied.
            self.discardPending();
            for (0..3) |v| sink.vwrite(@intCast(v), 4, 0); // waveform+gate off
        }
        while (self.ring.pop()) |raw| self.applyCmd(raw);

        // re-read like the chords: both arrays are live
        self.chip.banks = .{ self.pool, self.bank };

        // 6502 channel order 3->2->1 keeps the leftmost-wins filter
        // arbitration on simultaneous starts
        var vi: i8 = 2;
        while (vi >= 0) : (vi -= 1) {
            self.voiceFrame(@intCast(vi), &sink);
        }
        self.chip.writeCommon(&sink);
    }

    fn applyCmd(self: *SwJam, raw: u32) void {
        const kind: CmdKind = @enumFromInt(@as(u8, @truncate(raw >> 24)));
        const note: u8 = @truncate(raw);
        switch (kind) {
            .note_on => {
                const inst_idx: u16 = @truncate(raw >> 8);
                const voice = if (inst_idx == PREVIEW_IDX) PREVIEW_VOICE else blk: {
                    const v = self.next_voice % 3;
                    self.next_voice +%= 1;
                    break :blk v;
                };
                // forget any previous note mapped to this voice
                for (&self.note_voice) |*nv| {
                    if (nv.* == voice + 1) nv.* = 0;
                }
                self.note_voice[note & 0x7F] = voice + 1;
                self.pending[voice] = .{
                    .note = note,
                    .inst_idx = inst_idx,
                    .countdown = 0,
                    .fresh = true,
                    .staccato = false,
                };
            },
            .note_off => {
                const nv = self.note_voice[note & 0x7F];
                if (nv == 0) return;
                const voice = nv - 1;
                self.note_voice[note & 0x7F] = 0;
                if (self.pending[voice]) |p| {
                    if (p.note == note) {
                        // released before the start: cancel; the HR state
                        // (gate off) already silences the voice
                        self.pending[voice] = null;
                        return;
                    }
                }
                self.chip.voices[voice].gateOff(&self.chip, voice);
            },
            .all_off => {
                for (0..3) |v| {
                    self.pending[v] = null;
                    self.chip.voices[v].gateOff(&self.chip, @intCast(v));
                }
                @memset(&self.note_voice, 0);
            },
        }
    }

    /// Pool slot (S##), bank slot (W##) or the audition slot
    /// (PREVIEW_IDX). Null = the index names nothing any more: a rack
    /// delete shrank an array under an already-queued note. The reset
    /// voids the ring on every rebuild, so this is the belt to that
    /// braces — one compare on the audio thread against an out-of-bounds
    /// read in ReleaseFast (the s36 segfault's shape).
    pub fn instAt(self: *const SwJam, idx: u16) ?*const ins.SwInstrument {
        if (idx == PREVIEW_IDX) return &self.preview;
        if (idx < self.pool.len) return &self.pool[idx];
        const bi = idx - self.pool.len;
        if (bi >= self.bank.len) return null;
        return &self.bank[bi];
    }

    fn voiceFrame(self: *SwJam, voice: u8, sink: anytype) void {
        const v = &self.chip.voices[voice];
        if (self.pending[voice]) |*p| {
            if (p.fresh) {
                p.fresh = false;
                const inst_ = self.instAt(p.inst_idx) orelse {
                    self.pending[voice] = null;
                    return;
                };
                const hr: u8 = inst_.byte(ins.OFF_CTRL) & 3;
                if (hr != 0 and v.inst != null) {
                    // tick-0 equivalent: HR now, start hr frames later
                    p.countdown = @min(hr, 2);
                    p.staccato = v.hardRestartWith(inst_, sink, voice);
                    if (p.staccato) return; // staccato HR frame: rts path
                    // no chain override: a jam voice only gets here with an
                    // instrument already playing (the `v.inst != null` arm)
                    v.tickTablesOnly(&self.chip, sink, voice, null);
                    return;
                }
                // no HR (or silent voice): start immediately this frame
                v.noteStart(&self.chip, sink, voice, p.note, 0, inst_, true);
                v.writeWaveOnly(sink, voice);
                self.pending[voice] = null;
                return;
            }
            p.countdown -= 1;
            if (p.countdown == 0) {
                const inst_ = self.instAt(p.inst_idx) orelse {
                    self.pending[voice] = null;
                    return;
                };
                v.noteStart(&self.chip, sink, voice, p.note, 0, inst_, true);
                v.writeWaveOnly(sink, voice);
                self.pending[voice] = null;
                return; // tick-2: no tables on the start frame
            }
            // HR phase continues: old note's WF table only
            if (!p.staccato) v.tickTablesOnly(&self.chip, sink, voice, null);
            return;
        }
        v.tickFull(&self.chip, sink, voice);
    }
};

// ---------------------------------------------------------------- tests

test "ring is FIFO and drops when full" {
    var r = Ring{};
    try std.testing.expect(r.pop() == null);
    var i: u32 = 0;
    while (i < Ring.CAP) : (i += 1) try std.testing.expect(r.push(i));
    try std.testing.expect(!r.push(999)); // full
    i = 0;
    while (i < Ring.CAP) : (i += 1) try std.testing.expectEqual(i, r.pop().?);
    try std.testing.expect(r.pop() == null);
}

/// Engine-shaped register capture for jam tests.
const FakeEngine = struct {
    regs: [32]u8 = @splat(0),
    pub fn write(self: *FakeEngine, sid_idx: usize, addr: u8, value: u8) void {
        _ = sid_idx;
        if (addr < 32) self.regs[addr] = value;
    }
};

test "jam: THE IMPORT lends the audition its own chord table" {
    // s45. A foreign instrument's $7F arp names the SOURCE module's
    // chord number, so auditioning it against OUR table answers the
    // wrong question. Oracle: a preview with the source's table LENT
    // must write the same registers as the same instrument played with
    // that table installed as the session's — and a DIFFERENT table
    // must diverge, or the lending is decorative.
    const gpa = std.testing.allocator;
    // chord-demo.swm's only instrument: its arp column calls the chord
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/chord-demo.swm", 4096);
    defer gpa.free(bytes);
    const demo = try swmod.load(gpa, bytes);
    defer demo.deinit();
    var pool = [_]ins.SwInstrument{demo.instruments[0]};

    // "their" chord 1 (a major triad) and "ours" (something else)
    var theirs = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    var ours = [_]u8{ 0x00, 0x0B, 0x7F };
    var their_bases: [swmod.MAX_CHORDS]u8 = @splat(0);
    swmod.computeChordBases(&theirs, &their_bases);
    var our_bases: [swmod.MAX_CHORDS]u8 = @splat(0);
    swmod.computeChordBases(&ours, &our_bases);
    var their_slice: []u8 = &theirs;
    var our_slice: []u8 = &ours;

    // the reference: their table IS the session's, played from the pool
    var ref = SwJam{
        .pool = &pool,
        .chords_src = &their_slice,
        .chord_bases_src = &their_bases,
    };
    // the picker: OUR table is the session's, theirs is LENT
    var lent = SwJam{ .chords_src = &our_slice, .chord_bases_src = &our_bases };
    lent.preview = pool[0];
    lent.setPreviewChords(&theirs);
    // ... and the control: no lending, so it runs our chord
    var plain = SwJam{ .chords_src = &our_slice, .chord_bases_src = &our_bases };
    plain.preview = pool[0];

    var fe_ref = FakeEngine{};
    var fe_lent = FakeEngine{};
    var fe_plain = FakeEngine{};
    ref.pushNoteOn(0x30, 0);
    lent.pushPreviewOn(0x30);
    plain.pushPreviewOn(0x30);

    var diverged = false;
    var f: usize = 0;
    while (f < 40) : (f += 1) {
        ref.frame(&fe_ref);
        lent.frame(&fe_lent);
        plain.frame(&fe_plain);
        const a = fe_ref.regs[0..7];
        const b = fe_lent.regs[PREVIEW_VOICE * 7 ..][0..7];
        const c = fe_plain.regs[PREVIEW_VOICE * 7 ..][0..7];
        try std.testing.expectEqualSlices(u8, a, b); // the arp is THEIRS
        if (!std.mem.eql(u8, b, c)) diverged = true;
    }
    try std.testing.expect(diverged); // ... and it would not have been

    // ESC hands the table back: the next frame reads the session's
    lent.clearPreviewChords();
    lent.frame(&fe_lent);
    try std.testing.expectEqualSlices(u8, our_slice, lent.chip.chords);
}

test "jam: the audition slot IS the pool path (empty pool, same stream)" {
    // the file dialog's SPACE plays a .swi that was never loaded. Oracle:
    // the same instrument from the pool and from the preview slot must
    // write the same voice registers, frame for frame — the preview is a
    // slot, not a second code path. (The pool here is EMPTY: indexing it
    // at all would trap.)
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    var pool = [_]ins.SwInstrument{try ins.parseSwiFile(bytes)};

    var ref = SwJam{ .pool = &pool }; // loaded: lands on voice 0
    var prev = SwJam{}; // auditioned: lands on PREVIEW_VOICE
    prev.preview = pool[0];
    var fe_ref = FakeEngine{};
    var fe_prev = FakeEngine{};
    ref.pushNoteOn(0x30, 0);
    prev.pushPreviewOn(0x30);

    var f: usize = 0;
    var wrote_gate = false;
    while (f < 12) : (f += 1) {
        ref.frame(&fe_ref);
        prev.frame(&fe_prev);
        const a = fe_ref.regs[0..7]; // voice 0
        const b = fe_prev.regs[PREVIEW_VOICE * 7 ..][0..7];
        try std.testing.expectEqualSlices(u8, a, b);
        if (b[4] & 1 == 1) wrote_gate = true;
    }
    try std.testing.expect(wrote_gate); // it really sounded
}

// THE s44 BUG's pin, half one: WHERE a jam index lands. The rack lists
// every S## and then every W##, so index `pool.len + n` is the bank's
// n-th — and it must reach the module's array, not a copy of it, and not
// nothing at all (the concatenated snapshot made pushNoteOn's own
// validation `pool.len`-shaped: with two live slices, a W## index that
// only `count()` accepts is exactly the note m64 could not hear).
test "jam: an index past the pool names the SWM's own bank (S## then W##)" {
    const gpa = std.testing.allocator;
    const pb = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(pb);
    const bb = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/arp-major.swi", 4096);
    defer gpa.free(bb);
    var pool = [_]ins.SwInstrument{try ins.parseSwiFile(pb)};
    var bank = [_]ins.SwInstrument{ try ins.parseSwiFile(bb), try ins.parseSwiFile(pb) };

    var jam = SwJam{ .pool = &pool, .bank = &bank };
    try std.testing.expectEqual(@as(usize, 3), jam.count());
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &pool[0]), jam.instAt(0));
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &bank[0]), jam.instAt(1));
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &bank[1]), jam.instAt(2));
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, null), jam.instAt(3));
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &jam.preview), jam.instAt(PREVIEW_IDX));

    // and the W## really plays: the push survives, the voice captures
    // the BANK entry, and the ADSR on the wire is the bank's
    var fe = FakeEngine{};
    jam.pushNoteOn(0x30, 1);
    jam.frame(&fe);
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &bank[0]), jam.chip.voices[0].inst);
    try std.testing.expectEqual(bank[0].byte(ins.OFF_AD), fe.regs[5]);
    try std.testing.expectEqual(bank[0].byte(ins.OFF_SR), fe.regs[6]);
}

// THE s44 BUG itself: "I change pulse to triangle and the JAM still
// sounds like pulse — but the pattern plays the edit." The song reads
// `module.instruments` (swplayer.instAt); the jam read a concatenation
// of pool+bank copied once per graph build, so every W## edit was
// audible from the transport and never from the keyboard. The bank is a
// LIVE slice now: the same single store the UI thread publishes
// (swiedit.Patch.byte -> swiApply) is on the chip at the next note.
test "jam: a W## edit is heard on the next note (the bank is not a snapshot)" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    var bank = [_]ins.SwInstrument{try ins.parseSwiFile(bytes)};

    var jam = SwJam{ .bank = &bank }; // a NEW SWM: no loose .swi at all
    var fe = FakeEngine{};
    jam.pushNoteOn(0x30, 0);
    jam.frame(&fe);
    try std.testing.expectEqual(bank[0].byte(ins.OFF_AD), fe.regs[5]); // voice 0

    // the editor types one hex byte into the header's AD — one store
    // into the live slot, the way swiApply publishes it
    bank[0].data[ins.OFF_AD] = 0x5A;
    // the next note (round-robin: voice 1, registers 7..13) must carry it
    jam.pushNoteOn(0x32, 0);
    jam.frame(&fe);
    try std.testing.expectEqual(@as(u8, 0x5A), fe.regs[7 + 5]);

    // ... and so must the WF table, the field m64 actually changed:
    // TRIANGLE+gate ($11) into row 0, then listen for it on the wire
    // (the table starts the frame AFTER the note, and walks on from
    // there, so the pin is "it was written", not "on frame N")
    bank[0].data[ins.WF_TABLE] = 0x11;
    jam.pushNoteOn(0x34, 0); // voice 2: registers 14..20
    var heard_triangle = false;
    var f: usize = 0;
    while (f < 4) : (f += 1) {
        jam.frame(&fe);
        if (fe.regs[14 + 4] == 0x11) heard_triangle = true;
    }
    try std.testing.expect(heard_triangle);
}
// while the pool array reallocates under it, and a ringing voice holds
// `*const SwInstrument` INTO that array — so the teardown's
// reset_request must clear every captured pointer BEFORE the next
// frame renders. This asserts the reset half; teardownGraph stores the
// request (main.zig).
test "jam: reset_request clears the voices' captured instrument pointers" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    var pool = [_]ins.SwInstrument{try ins.parseSwiFile(bytes)};

    var jam = SwJam{ .pool = &pool };
    var fe = FakeEngine{};
    jam.pushNoteOn(0x30, 0);
    jam.frame(&fe);
    // the voice is ringing and points INTO the pool array
    try std.testing.expectEqual(@as(?*const ins.SwInstrument, &pool[0]), jam.chip.voices[0].inst);

    // the teardown's move: the pool is about to be freed
    jam.reset_request.store(true, .release);
    jam.pool = &.{};
    jam.frame(&fe);
    // no voice may still hold a pointer the old array owned
    for (jam.chip.voices) |v|
        try std.testing.expectEqual(@as(?*const ins.SwInstrument, null), v.inst);
    try std.testing.expect(fe.regs[4] & 1 == 0); // gate off, tail silenced
}

// The reset also VOIDS the ring (s41): a queued note-on carries an
// index push-validated against the pool BEFORE the swap. One input
// batch can hold both the push and a rack delete's whole device-stopped
// cycle, and after the shrink that index is past the new pool's end —
// in ReleaseFast, `&pool[idx]` through it is the s36 segfault's
// sibling. The first frame after a rebuild must DROP stale intents.
// (In this Debug test the un-drained pop would panic on the OOB index.)
test "jam: reset_request drops queued commands (a stale index never applies)" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    var pool = [_]ins.SwInstrument{ try ins.parseSwiFile(bytes), try ins.parseSwiFile(bytes) };

    var jam = SwJam{ .pool = &pool };
    var fe = FakeEngine{};
    // pushed against the 2-instrument pool...
    jam.pushNoteOn(0x30, 1);
    // ...then the delete's cycle shrinks it to 1 and stores the reset
    jam.reset_request.store(true, .release);
    jam.pool = pool[0..1];
    jam.frame(&fe);
    // the stale note-on must not have started anything
    for (jam.chip.voices) |v|
        try std.testing.expectEqual(@as(?*const ins.SwInstrument, null), v.inst);
}

test "jam: first note starts immediately; retrigger runs the HR pipeline" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    var pool = [_]ins.SwInstrument{try ins.parseSwiFile(bytes)};
    const inst_ = &pool[0];

    var jam = SwJam{ .pool = &pool };
    var fe = FakeEngine{};

    // note 1 -> voice 0, silent voice: starts this very frame
    jam.pushNoteOn(0x30, 0);
    jam.frame(&fe);
    try std.testing.expectEqual(inst_.byte(ins.OFF_AD), fe.regs[5]);
    try std.testing.expectEqual(inst_.byte(ins.OFF_SR), fe.regs[6]);

    // notes 2,3 occupy voices 1,2; note 4 wraps to the busy voice 0
    jam.pushNoteOn(0x32, 0);
    jam.frame(&fe);
    jam.pushNoteOn(0x34, 0);
    jam.frame(&fe);

    // bass-drum has hr_timer=2: the retrigger frame must write HR-ADSR
    jam.pushNoteOn(0x36, 0);
    jam.frame(&fe);
    try std.testing.expectEqual(inst_.byte(ins.OFF_HR_AD), fe.regs[5]); // $0F
    try std.testing.expectEqual(inst_.byte(ins.OFF_HR_SR), fe.regs[6]); // $F0
    try std.testing.expect(fe.regs[4] & 1 == 0); // gate masked off

    jam.frame(&fe); // HR phase frame 2
    jam.frame(&fe); // note start: real ADSR back
    try std.testing.expectEqual(inst_.byte(ins.OFF_AD), fe.regs[5]);
    try std.testing.expectEqual(inst_.byte(ins.OFF_SR), fe.regs[6]);
}
