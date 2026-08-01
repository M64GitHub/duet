//! M7 hybrid binding — SID-Wizard voices driven by the IT tracker clock.
//!
//! SID-Wizard's own row grid spreads a note over three player calls:
//! tick 0 fetches the row and runs the hard-restart phase (ctrl bit1),
//! tick 1 runs HR again (ctrl bit0), tick 2 starts the note. The hybrid
//! binding runs the SAME spread shifted two ticks early: the IT player
//! peeks the upcoming row two ticks before it lands (all IT control flow
//! is decided on row tick 0, so the peek is exact), runs the HR phase on
//! those two lead ticks, and starts the note ON the row boundary — SID
//! notes land tight with PCM notes, and each voice sees the identical
//! call sequence the real SW player would produce. At 125 BPM x speed 6
//! (= 50 Hz ticks) every hybrid tick corresponds 1:1 to a SW player
//! call, offset by two — the oracle test at the bottom exploits that.
//!
//! IT -> SW note mapping: sw = it - 12 (IT internal 70 = A-5 = 440 Hz,
//! SW freq-table index 58 = A-440), octave-folded into SW's 1..$5F.
//!
//! Pure Zig (no C imports) so player.zig can depend on it and
//! `zig build test` stays reSID-free. Register writes go through a
//! runtime fn pointer (engine, trace, or test capture).
//!
//! Owned by the audio thread; the UI talks through reset_request only.

const std = @import("std");
const swinst = @import("swinst.zig");
const swv = @import("swvoice.zig");

pub const NOTE_FADE: u8 = 253; // IT ~~~ (== gate off here: no NNA on SID)
pub const NOTE_CUT: u8 = 254; // IT ^^^ (forced gate off, release table skipped)
pub const NOTE_OFF: u8 = 255; // IT === (SW gate off incl. release pointers)

/// IT internal note (1..120) -> SW note (1..$5F), octave-folded.
pub fn mapNote(it_note: u8) u8 {
    var n: i16 = @as(i16, it_note) - 12;
    while (n > 0x5F) n -= 12;
    while (n < 1) n += 12;
    return @intCast(n);
}

/// One SID channel's slice of a pattern row, as the player hands it over.
pub const RowIn = struct {
    note: u8 = 0, // IT encoding: 0 empty, 1..120, 253/254/255 fade/cut/off
    ins: u8 = 0, // 1-based into the SWI pool, 0 = none
    delay: u8 = 0, // SDx ticks (row dispatch only; HR timing is unaffected)
};

/// Everything the player tells the driver about one tracker tick.
pub const TickIn = struct {
    new_row: bool = false, // this tick latched a new row (notes dispatch now)
    row: [3]RowIn = @splat(.{}), // latched cells, valid when new_row
    fetch: ?[3]RowIn = null, // peeked next-row cells (stage A), once per row
    fetch_mask: u8 = 2, // HR ctrl mask for the fetch tick (3 = compressed)
    hr1: bool = false, // stage B tick (HR ctrl mask 1)
};

pub const WriteFn = *const fn (ctx: *anyopaque, addr: u8, val: u8) void;

fn nullWrite(ctx: *anyopaque, addr: u8, val: u8) void {
    _ = ctx;
    _ = addr;
    _ = val;
}
var null_ctx: u8 = 0;

const ChainAction = enum { full, tables_only, none };

/// Fetched-but-not-started note state per voice (the SW "pending note"
/// that exists between tick 0 and tick 2 of the real player).
const Pending = struct {
    armed: bool = false, // stage A ran for the upcoming row
    note: u8 = 0, // SW note 1..$5F; 0 = row has no real note
    ins: u8 = 0, // 1-based pool index from the peeked cell
    start_wait: u8 = 0, // SDx: dispatch this many ticks after the row tick
    row_cell: RowIn = .{}, // latched cell for a delayed dispatch
};

pub const HybridSid = struct {
    chip: swv.SwChip = .{},
    /// Immutable after load (audio thread reads only).
    pool: []const swinst.SwInstrument = &.{},
    /// CURINS per voice, 1-based into pool; 0 = none selected yet — the
    /// CNTPLAY guard: no chain runs on a voice until a pattern selects an
    /// instrument (player.asm 2058-2061, same rule as swplayer).
    cur_ins: [3]u8 = @splat(0),
    pend: [3]Pending = @splat(.{}),

    write_fn: WriteFn = nullWrite,
    write_ctx: *anyopaque = &null_ctx,

    /// UI sets this on stop/rewind; the audio thread clears voice state
    /// and silences the chip at the next opportunity.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    const Sink = struct {
        h: *HybridSid,
        pub inline fn vwrite(self: *const Sink, voice: u8, reg: u8, val: u8) void {
            self.h.write_fn(self.h.write_ctx, voice * 7 + reg, val);
        }
        pub inline fn write(self: *const Sink, reg: u8, val: u8) void {
            self.h.write_fn(self.h.write_ctx, reg, val);
        }
    };

    /// Full state clear + gate-off writes (audio thread; also safe before
    /// audio starts). Mirrors swplayer's reset: waveform+gate zeroed.
    pub fn hardReset(self: *HybridSid) void {
        const keep_pool = self.pool;
        const keep_fn = self.write_fn;
        const keep_ctx = self.write_ctx;
        self.chip = .{};
        self.cur_ins = @splat(0);
        self.pend = @splat(.{});
        self.pool = keep_pool;
        self.write_fn = keep_fn;
        self.write_ctx = keep_ctx;
        const sink = Sink{ .h = self };
        var voice: u8 = 0;
        while (voice < 3) : (voice += 1) sink.vwrite(voice, 4, 0);
    }

    fn instrument(self: *const HybridSid, num: u8) ?*const swinst.SwInstrument {
        if (num == 0 or num > self.pool.len) return null;
        return &self.pool[num - 1];
    }

    /// One tracker tick for the whole chip: per-voice transport role +
    /// chain in SW channel order 3 -> 2 -> 1, then COMMONREGS.
    pub fn tick(self: *HybridSid, in: *const TickIn) void {
        if (self.reset_request.swap(false, .acq_rel)) self.hardReset();
        const sink = Sink{ .h = self };
        var vi: i8 = 2;
        while (vi >= 0) : (vi -= 1) {
            self.voiceTick(@intCast(vi), in, &sink);
        }
        self.chip.writeCommon(&sink);
    }

    fn voiceTick(self: *HybridSid, vi: u8, in: *const TickIn, sink: *const Sink) void {
        const v = &self.chip.voices[vi];
        var action: ChainAction = .full;

        // stage A: peeked row arrives — arm pending, HR phase (SW tick 0).
        // Ordered before dispatch so a compressed row+fetch tick (speed 2)
        // lets the dispatched note's ADSR win the tick. An SDx wait in
        // flight keeps its slot (the delayed note beats the next row's HR).
        const fetched_now = in.fetch != null;
        if (in.fetch) |cells| {
            if (self.pend[vi].start_wait == 0) {
                const c = cells[vi];
                self.pend[vi] = .{
                    .armed = true,
                    .note = if (c.note >= 1 and c.note <= 120) mapNote(c.note) else 0,
                    .ins = c.ins,
                };
                action = self.hrPhase(vi, in.fetch_mask, sink);
            }
        } else if (in.hr1 and self.pend[vi].armed) {
            // stage B (SW tick 1)
            action = self.hrPhase(vi, 1, sink);
        }

        if (in.new_row) {
            const cell = in.row[vi];
            if (cell.delay != 0) {
                // SDx: defer the cell; old note's tables only while waiting
                // (like the HR-hold frames — our extension, SW has no SDx)
                self.pend[vi] = .{
                    .start_wait = cell.delay,
                    .row_cell = .{ .note = cell.note, .ins = cell.ins },
                };
                action = .tables_only;
            } else {
                action = self.dispatchCell(vi, cell, sink);
                // consume the pending this row was armed with — but a fetch
                // that arrived THIS tick belongs to the next row already
                if (!fetched_now) self.pend[vi] = .{};
            }
        } else if (self.pend[vi].start_wait > 0) {
            self.pend[vi].start_wait -= 1;
            if (self.pend[vi].start_wait == 0) {
                action = self.dispatchCell(vi, self.pend[vi].row_cell, sink);
                self.pend[vi] = .{};
            } else {
                action = .tables_only;
            }
        }

        // CNTPLAY guard: no chain until an instrument was ever selected
        if (self.cur_ins[vi] == 0) return;
        switch (action) {
            .full => v.tickFull(&self.chip, sink, vi),
            .tables_only => v.tickTablesOnly(&self.chip, sink, vi),
            .none => {},
        }
    }

    /// HARDRST mirror (swplayer.hardRestartPhase without the SW FX-column
    /// guards — IT columns carry no portamento/legato toward SW yet).
    fn hrPhase(self: *HybridSid, vi: u8, mask: u8, sink: *const Sink) ChainAction {
        const p = &self.pend[vi];
        if (p.note == 0) return .full; // no real note pending
        const v = &self.chip.voices[vi];
        // the compare chain leaves C=0 for a plain ins number / empty FX
        v.wr_carry = false;
        const insnum = if (p.ins != 0) p.ins else self.cur_ins[vi];
        const upcoming = self.instrument(insnum) orelse return .tables_only;
        if (upcoming.byte(swinst.OFF_CTRL) & mask != 0) {
            if (v.hardRestartWith(upcoming, sink, vi)) return .none; // staccato
        }
        return .tables_only;
    }

    /// TICK_2 mirror: instrument select, note dispatch. No SW FX columns.
    fn dispatchCell(self: *HybridSid, vi: u8, cell: RowIn, sink: *const Sink) ChainAction {
        const v = &self.chip.voices[vi];
        var ins_selected = false;
        if (cell.ins != 0) {
            self.cur_ins[vi] = cell.ins; // SW selects even out-of-range
            ins_selected = true;
        }
        const inst_ = self.instrument(self.cur_ins[vi]) orelse {
            v.writeWaveOnly(sink, vi);
            return .none;
        };
        v.inst = inst_;

        switch (cell.note) {
            0 => return .full,
            NOTE_OFF, NOTE_FADE => {
                v.gateOff(&self.chip, vi);
                return .full;
            },
            NOTE_CUT => {
                // forced cut: mask the gate directly, release tables skipped
                v.ptn_gate = 0xFE;
                v.wf_ghost &= 0xFE;
                return .full;
            },
            else => {
                if (cell.note > 120) return .full; // unknown marker
                v.noteStart(&self.chip, sink, vi, mapNote(cell.note), 0, inst_, ins_selected);
                v.writeWaveOnly(sink, vi);
                return .none; // no tables on the note-start frame
            },
        }
    }
};

// ------------------------------------------------------------------ tests

const CaptureSink = struct {
    regs: [32]u8 = @splat(0),
    wrote: [32]bool = @splat(false),
    writes: usize = 0,
    fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        if (addr < 32) {
            self.regs[addr] = val;
            self.wrote[addr] = true;
        }
        self.writes += 1;
    }
    fn clearFlags(self: *CaptureSink) void {
        self.wrote = @splat(false);
    }
};

fn loadBassDrum(gpa: std.mem.Allocator) !swinst.SwInstrument {
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swi/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    return try swinst.parseSwiFile(bytes);
}

test "note mapping: A-5 (440 Hz) lands on SW index 58, folding stays in range" {
    try std.testing.expectEqual(@as(u8, 58), mapNote(70));
    try std.testing.expectEqual(@as(u8, 49), mapNote(61)); // C-5 -> SW C-4
    // extremes fold by octaves instead of clamping flat
    try std.testing.expectEqual(@as(u8, 1), mapNote(1)); // C-0: -11 -> +12 = 1
    try std.testing.expect(mapNote(120) <= 0x5F);
    try std.testing.expect(mapNote(120) >= 0x54); // folded, same pitch class
}

test "hybrid spread mirrors SW: cold start, then fetch/HR/HR/start" {
    const gpa = std.testing.allocator;
    var pool = [_]swinst.SwInstrument{try loadBassDrum(gpa)};
    const inst_ = &pool[0];

    var cap = CaptureSink{};
    var h = HybridSid{ .pool = &pool };
    h.write_fn = CaptureSink.writeFn;
    h.write_ctx = &cap;

    // first row: no prior fetch possible — note starts immediately
    // (bass-drum frame1-wf is $00: the start tick parks the oscillator)
    var in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1 };
    h.tick(&in);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_AD), cap.regs[5]);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_SR), cap.regs[6]);
    try std.testing.expectEqual(@as(u8, 1), h.cur_ins[0]);

    // first chain tick executes WF row 0: $81 noise+gate
    h.tick(&.{});
    try std.testing.expect(cap.regs[4] & 1 != 0); // gate on, note ringing

    // stage A: fetch the next row -> HR ADSR lands, gate masked
    // (bass-drum ctrl bit1 set: HR on the mask-2 tick)
    cap.clearFlags();
    in = TickIn{ .fetch_mask = 2 };
    in.fetch = @splat(.{});
    in.fetch.?[0] = .{ .note = 61, .ins = 1 };
    h.tick(&in);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_HR_AD), cap.regs[5]);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_HR_SR), cap.regs[6]);
    try std.testing.expect(cap.regs[4] & 1 == 0); // gate masked off

    // stage B (mask 1): bass-drum has bit1 only -> no HR rewrite, but the
    // voice keeps running tables-only with the gate still masked
    cap.clearFlags();
    h.tick(&.{ .hr1 = true });
    try std.testing.expect(cap.regs[4] & 1 == 0);

    // row tick: real ADSR back; gate returns when WF row 0 runs again
    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1 };
    h.tick(&in);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_AD), cap.regs[5]);
    try std.testing.expectEqual(inst_.byte(swinst.OFF_SR), cap.regs[6]);
    h.tick(&.{});
    try std.testing.expect(cap.regs[4] & 1 != 0);
}

test "CNTPLAY guard: no chain, no ADSR before the first instrument" {
    const gpa = std.testing.allocator;
    var pool = [_]swinst.SwInstrument{try loadBassDrum(gpa)};

    var cap = CaptureSink{};
    var h = HybridSid{ .pool = &pool };
    h.write_fn = CaptureSink.writeFn;
    h.write_ctx = &cap;

    // rows with notes but no instrument column: nothing may sound
    var in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61 }; // no ins
    h.tick(&in);
    h.tick(&.{});
    try std.testing.expect(!cap.wrote[0] and !cap.wrote[1]); // no freq
    try std.testing.expect(!cap.wrote[5] and !cap.wrote[6]); // no ADSR
    try std.testing.expectEqual(@as(u8, 0), h.cur_ins[0]);
}

test "note off uses the instrument release; cut masks the gate hard" {
    const gpa = std.testing.allocator;
    var pool = [_]swinst.SwInstrument{try loadBassDrum(gpa)};

    var cap = CaptureSink{};
    var h = HybridSid{ .pool = &pool };
    h.write_fn = CaptureSink.writeFn;
    h.write_ctx = &cap;

    var in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1 };
    h.tick(&in);
    h.tick(&.{});

    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = NOTE_OFF };
    h.tick(&in);
    const v = &h.chip.voices[0];
    const goff = pool[0].byte(swinst.OFF_GATEOFF_WF);
    if (goff != 0) {
        try std.testing.expectEqual(goff, v.wft_pos); // release via table
    } else {
        try std.testing.expectEqual(@as(u8, 0xFE), v.ptn_gate);
    }

    // retrigger, then hard cut
    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1 };
    h.tick(&in);
    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = NOTE_CUT };
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 0xFE), v.ptn_gate);
    try std.testing.expect(v.wf_ghost & 1 == 0);
}
