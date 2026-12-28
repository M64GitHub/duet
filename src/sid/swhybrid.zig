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
//! SD FX (session 12): the SW-in-IT dialect's FX bytes EXECUTE here —
//! hybrid-local mirrors of swplayer's INSPTFX/SMALPFX/big-FX dispatch
//! and the HARDRST guards (incl. the carry quirk) over the same shared
//! SwVoice/SwChip state. swplayer stays untouched; the SWM register
//! oracle carries zero risk. Excluded on principle: the tempo family
//! $10-$15 and the $1D/$1E delays — IT owns time (the M8a covenant;
//! IT's SDx already delays SD rows via RowIn.delay). Chord FX run
//! verbatim but stay inert until a project-level chord table exists
//! (loose .swi rigs keep the single-return DEFAULT_CHORDS).
//!
//! TIGHT (XXXV.3b, the project's `sid_timing`): SID-Wizard's note is
//! silent in its first tick, so on the row it is heard one tick after a
//! sample. With the switch on, a note of that kind makes the same calls
//! one tick sooner — fetch at 3 ticks before the row, restart at 2, start
//! at 1 — and the row's own tick is its first tone. An instrument that
//! sounds at once, a glide, a legato, `===` and an effect alone stay on
//! the row. What the ring hears stays on the row, too. Off, not one call
//! is another.
//!
//! Pure Zig (no C imports) so player.zig can depend on it and
//! `zig build test` stays reSID-free. Register writes go through a
//! runtime fn pointer (engine, trace, or test capture).
//!
//! Owned by the audio thread; the UI talks through reset_request only.

const std = @import("std");
const swinst = @import("swinst.zig");
const swv = @import("swvoice.zig");
const swmod = @import("swmod.zig");
const rig = @import("rig.zig");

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

/// One SID channel's slice of a pattern row, as the player hands it
/// over — the SW-in-IT dialect already DECODED (sdfx.decodeSdFx at
/// the player boundary; the $17 small-FX escape is invisible here).
pub const RowIn = struct {
    note: u8 = 0, // IT encoding: 0 empty, 1..120, 253/254/255 fade/cut/off
    ins: u8 = 0, // CURIFX verbatim: $01-$3E pool select, $3F legato,
    // $40-$7F ins-column small-FX, 0 = none
    fx: u8 = 0, // CURFX2: $01-$1F big-FX, $20-$FF small-FX byte, 0 = none
    val: u8 = 0, // CURVAL: the big-FX parameter
    delay: u8 = 0, // SDx ticks (row dispatch only; HR timing is unaffected)
};

/// Everything the player tells the driver about one tracker tick.
pub const TickIn = struct {
    new_row: bool = false, // this tick latched a new row (notes dispatch now)
    row: [3]RowIn = @splat(.{}), // latched cells, valid when new_row
    fetch: ?[3]RowIn = null, // peeked next-row cells (stage A), once per row
    fetch_mask: u8 = 2, // HR ctrl mask for the fetch tick (3 = compressed)
    hr1: bool = false, // stage B tick (HR ctrl mask 1)
    /// TIGHT: the switch as it stands on this tick.
    tight: bool = false,
    /// How many ticks away the next NEW row is (1 = the next tick);
    /// 255 = further than anybody looks, or an SEx repeat comes first.
    until: u8 = 255,
    /// The coming row's cells on its last three ticks, for the notes that
    /// start before it. Null: nothing may start early (the switch is off,
    /// the song ends, a bounced block ends).
    ahead: ?[3]RowIn = null,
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
    ins: u8 = 0, // CURIFX from the peeked cell (verbatim)
    fx: u8 = 0, // CURFX2 from the peeked cell — the HR guards read it
    start_wait: u8 = 0, // SDx: dispatch this many ticks after the row tick
    row_cell: RowIn = .{}, // latched cell for a delayed dispatch
};

/// TIGHT: how far the coming row's note has come before its row.
const Road = enum {
    none, // the usual road's, or nothing fetched yet
    late, // a note took this voice's tick: its restart is one tick, mask 3
    restart, // fetched: the restart's second tick is next
    start, // nothing left but its start
};

/// TIGHT: a note that has started and is not on its own tick yet. The next
/// tick is: its first tone, and the ring and the note flash hear of it.
const Begun = struct {
    cell: RowIn,
    delayed: bool, // an SDx note: its tick is inside the row
    evs: [3]Ev = undefined, // a note, the ins column's byte, the FX
    n: u8 = 0,
};

/// XXI.d — what the ring hears from an SD column: the driver's own
/// decision at a cell's dispatch, in the dialect's bytes.
pub const EvKind = enum(u8) { note_on, note_off, effect };
pub const Ev = struct { kind: EvKind, a: u8 = 0, b: u8 = 0 };
pub const EventFn = *const fn (ctx: *anyopaque, chip: u8, voice: u8, ev: Ev) void;

pub const HybridSid = struct {
    chip: swv.SwChip = .{},
    /// LIVE chord source (s37 follow-up): the SESSION's chord table —
    /// the hybrid's own comment always said chords run verbatim and
    /// only lacked "a project chord table"; this is it. Re-read each
    /// tick (the buffer is immortal, the swplayer torn-read argument);
    /// null keeps the bare single-return default.
    chords_src: ?*const []u8 = null,
    chord_bases_src: ?*const [swmod.MAX_CHORDS]u8 = null,
    /// Immutable after load (audio thread reads only).
    pool: []const swinst.SwInstrument = &.{},
    /// CURINS per voice, 1-based into pool; 0 = none selected yet — the
    /// CNTPLAY guard: no chain runs on a voice until a pattern selects an
    /// instrument (player.asm 2058-2061, same rule as swplayer).
    cur_ins: [3]u8 = @splat(0),
    pend: [3]Pending = @splat(.{}),
    /// TIGHT, per voice: the coming note's road, and the note that has
    /// started a tick before its own.
    road: [3]Road = @splat(.none),
    begun: [3]?Begun = @splat(null),
    /// ... whose start is under way: what it tells is kept for its tick.
    starting: ?*Begun = null,

    write_fn: WriteFn = nullWrite,
    write_ctx: *anyopaque = &null_ctx,
    /// XXI.d — THE EVENT RING's SD hook: what this driver decided at a
    /// cell's dispatch (a note start, a gate-off, an effect byte), told
    /// to the player, which stamps it with the tick's frame and pushes
    /// it. Null = nobody listens. `event_idx` is the chip's rig index
    /// (the player maps chip:voice back to the pattern channel).
    event_fn: ?EventFn = null,
    event_ctx: *anyopaque = &null_ctx,
    event_idx: u8 = 0,

    /// How many chips the RIG this one belongs to has live. Only the
    /// pitch lookup cares: an arp index past FREQTBL's 96 notes reads the
    /// player's own code, and that code moves with CHN_AMOUNT
    /// (swtables.SEQFX). A duet's export is a .swm/.sws/.swt/.swq chosen
    /// by exactly this count, so telling the hybrid keeps the export
    /// oracle's two sides — this chip and the SwPlayer replaying what we
    /// wrote — reading the same bytes.
    sid_amount: u8 = 1,

    /// UI sets this on stop/rewind; the audio thread clears voice state
    /// and silences the chip at the next opportunity.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Per-voice NOTE TRIGGER counter (wraps) — the UI's note flash. Only
    /// a real note start bumps it: porta and legato rows glide into the
    /// new pitch without retriggering, and a wobbling envelope is not a
    /// note (the level-jump heuristic could not tell those apart).
    note_trig: [3]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0)),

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
        // (the event hook is never touched here: only the chip state resets)
        self.chip = .{};
        for (&self.chip.voices) |*v| v.sid_amount = self.sid_amount;
        self.cur_ins = @splat(0);
        self.pend = @splat(.{});
        self.road = @splat(.none);
        self.begun = @splat(null);
        self.pool = keep_pool;
        self.write_fn = keep_fn;
        self.write_ctx = keep_ctx;
        const sink = Sink{ .h = self };
        var voice: u8 = 0;
        while (voice < 3) : (voice += 1) sink.vwrite(voice, 4, 0);
    }

    /// NOBODY RENDERS (XXXV.4): two S## changed places. What sounds goes on
    /// with its own instrument; with `cells` the patterns were renumbered, so
    /// the numbers read from them before that are, too.
    pub fn renumber(self: *HybridSid, a: u8, b: u8, cells: bool) void {
        if (@max(a, b) >= self.pool.len) return;
        self.chip.repoint(&self.pool[a], &self.pool[b]);
        if (!cells) return;
        for (&self.cur_ins) |*n| n.* = rig.renumbered(n.*, a + 1, b + 1);
        for (&self.pend) |*p| {
            p.ins = rig.renumbered(p.ins, a + 1, b + 1);
            p.row_cell.ins = rig.renumbered(p.row_cell.ins, a + 1, b + 1);
        }
        for (&self.begun) |*m| if (m.*) |*x| {
            x.cell.ins = rig.renumbered(x.cell.ins, a + 1, b + 1);
        };
    }

    fn instrument(self: *const HybridSid, num: u8) ?*const swinst.SwInstrument {
        if (num == 0 or num > self.pool.len) return null;
        return &self.pool[num - 1];
    }

    /// What a cell's dispatch tells. A note that starts early is told of on
    /// its own tick, where its tone is.
    fn event(self: *HybridSid, vi: u8, ev: Ev) void {
        if (self.starting) |b| {
            b.evs[b.n] = ev;
            b.n += 1;
            return;
        }
        if (ev.kind == .note_on) {
            // the UI's note flash counts NOTES, not gates (s117):
            // the porta row, the glide, the L= legato and the plain
            // start all play this note (swplayer's own placement) — and
            // the ring's note_on with it (XXI.d), the same law
            const nt = &self.note_trig[vi];
            nt.store(nt.load(.monotonic) +% 1, .monotonic);
        }
        if (self.event_fn) |f| f(self.event_ctx, self.event_idx, vi, ev);
    }

    /// Is a note on its way to an early start? Then it goes on, whatever
    /// the switch says by now.
    pub fn underway(self: *const HybridSid) bool {
        for (self.road) |r| if (r != .none) return true;
        return false;
    }

    /// The transport stands still and the chips have been silenced. A note
    /// that had started and not sounded starts again on its own tick, the
    /// way it does with the switch off.
    pub fn parked(self: *HybridSid) void {
        for (&self.begun, &self.pend) |*b, *p| {
            if (b.*) |n| if (n.delayed) {
                p.* = .{ .start_wait = 1, .row_cell = n.cell };
            };
            b.* = null;
        }
    }

    /// One tracker tick for the whole chip: per-voice transport role +
    /// chain in SW channel order 3 -> 2 -> 1, then COMMONREGS.
    pub fn tick(self: *HybridSid, in: *const TickIn) void {
        if (self.reset_request.swap(false, .acq_rel)) self.hardReset();
        if (self.chords_src) |cs| {
            self.chip.chords = cs.*;
            if (self.chord_bases_src) |bs| self.chip.chord_bases = bs;
        }
        // what a table read past an instrument's end finds: the pool lies
        // in the export exactly as it does here, slot after slot
        self.chip.banks = .{ self.pool, &.{} };
        const sink = Sink{ .h = self };
        var vi: i8 = 2;
        while (vi >= 0) : (vi -= 1) {
            self.voiceTick(@intCast(vi), in, &sink);
        }
        self.chip.writeCommon(&sink);
    }

    fn voiceTick(self: *HybridSid, vi: u8, in: *const TickIn, sink: *const Sink) void {
        var action: ChainAction = .full;
        const began = self.arrive(vi, in); // TIGHT: this row's note has started
        const early = self.comesEarly(vi, in); // ... and the next row's will
        if (!early) self.road[vi] = .none;

        // stage A: peeked row arrives — arm pending, HR phase (SW tick 0).
        // Ordered before dispatch so a compressed row+fetch tick (speed 2)
        // lets the dispatched note's ADSR win the tick. An SDx wait in
        // flight keeps its slot (the delayed note beats the next row's HR).
        const fetched_now = in.fetch != null;
        if (early and in.until == 2) {
            // TIGHT: the restart's last tick before the start. Fetched just
            // now, it is one tick for both of them, as at speed 1.
            switch (self.road[vi]) {
                .restart => action = self.hrPhase(vi, 1, sink),
                .start => {}, // given up for the delayed note before it
                .none, .late => if (!self.waits(vi, in)) {
                    self.arm(vi, in.ahead.?[vi]);
                    action = self.hrPhase(vi, 3, sink);
                },
            }
            self.road[vi] = .start;
        } else if (early and in.until == 1 and self.road[vi] == .start and !self.waits(vi, in)) {
            // TIGHT: the note starts, and the row's own tick is its first tone
            self.road[vi] = .none;
            self.pend[vi] = .{};
            return self.chain(vi, self.startEarly(vi, in.ahead.?[vi], false, sink), sink);
        } else if (in.fetch) |cells| {
            if (self.pend[vi].start_wait == 0) {
                self.arm(vi, cells[vi]);
                action = self.hrPhase(vi, in.fetch_mask, sink);
            }
        } else if (in.hr1 and self.pend[vi].armed) {
            // stage B (SW tick 1)
            action = self.hrPhase(vi, 1, sink);
        }

        var struck = false; // a note starts on this tick, on its own
        if (in.new_row) {
            const cell = in.row[vi];
            if (began) {
                action = .full; // its first tone; the cell is done
                if (!fetched_now) self.pend[vi] = .{};
            } else if (cell.delay != 0) {
                // SDx: defer the cell; old note's tables only while waiting
                // (like the HR-hold frames — our extension, SW has no SDx)
                self.pend[vi] = .{
                    .start_wait = cell.delay,
                    .row_cell = .{
                        .note = cell.note,
                        .ins = cell.ins,
                        .fx = cell.fx,
                        .val = cell.val,
                    },
                };
                action = self.delayed(vi, in, sink);
            } else {
                struck = self.restarts(vi, cell);
                action = self.dispatchCell(vi, cell, sink);
                // consume the pending this row was armed with — but a fetch
                // that arrived THIS tick belongs to the next row already
                if (!fetched_now) self.pend[vi] = .{};
            }
        } else if (self.pend[vi].start_wait > 0) {
            self.pend[vi].start_wait -= 1;
            if (self.pend[vi].start_wait == 0) {
                struck = self.restarts(vi, self.pend[vi].row_cell);
                action = self.dispatchCell(vi, self.pend[vi].row_cell, sink);
                self.pend[vi] = .{};
            } else {
                action = self.delayed(vi, in, sink);
            }
        }

        if (early and in.until == 3) {
            // TIGHT's stage A, behind what this tick has of its own (at
            // speed 3 that is the row's cell, one tick before it as ever)
            if (self.pend[vi].start_wait != 0 or self.begun[vi] != null) {
                self.road[vi] = .start; // the delayed note keeps the slot
            } else if (struck) {
                self.road[vi] = .late; // and a note its first tick
            } else {
                self.arm(vi, in.ahead.?[vi]);
                action = self.hrPhase(vi, 2, sink);
                self.road[vi] = .restart;
            }
        }
        self.chain(vi, action, sink);
    }

    /// The voice's tables for this tick.
    fn chain(self: *HybridSid, vi: u8, action: ChainAction, sink: *const Sink) void {
        const v = &self.chip.voices[vi];
        // CNTPLAY guard: no chain until an instrument was ever selected.
        // Unlike SwPlayer this also covers HRENDER, and deliberately: the
        // 6502's unguarded entries run over "instrument 0", which is an
        // artifact of the EXPORTER's pointer table (INSPT[0] == INSPT[1]).
        // A DUET pool is a list of .swi files with no such slot, so an SD
        // column that never named an instrument has nothing to run.
        if (self.cur_ins[vi] == 0) return;
        switch (action) {
            .full => v.tickFull(&self.chip, sink, vi),
            .tables_only => v.tickTablesOnly(&self.chip, sink, vi, null),
            .none => {},
        }
    }

    /// The peeked cell becomes the pending note.
    fn arm(self: *HybridSid, vi: u8, c: RowIn) void {
        self.pend[vi] = .{
            .armed = true,
            .note = if (c.note >= 1 and c.note <= 120) mapNote(c.note) else 0,
            .ins = c.ins,
            .fx = c.fx,
        };
    }

    // -------------------------------------------------------------- TIGHT

    /// Does this cell strike its note anew? Not a tone portamento, a pending
    /// note slide or a legato: their tone sounds already, and it would
    /// change its pitch before the row.
    fn restarts(self: *const HybridSid, vi: u8, c: RowIn) bool {
        return c.note >= 1 and c.note <= 120 and c.fx != 0x03 and c.ins != 0x3F and
            self.chip.voices[vi].slidevib != 0xFF;
    }

    /// THE RULE: a note whose first tick makes no tone of its own starts
    /// one tick early. `cur` is the instrument a cell without a number plays.
    fn startsSilent(self: *const HybridSid, vi: u8, c: RowIn, cur: u8) bool {
        if (!self.restarts(vi, c)) return false;
        const i = self.instrument(if (c.ins != 0 and c.ins < 0x3F) c.ins else cur) orelse return false;
        // no first-frame waveform: the note before it stands there, gate
        // off, and this one's tone comes with its table
        if (i.byte(swinst.OFF_CTRL) & 8 == 0) return true;
        // a filter program of its own (`filterArbitrate`) runs from the
        // second tick: until then the filter is the note's before it
        const flt = self.chip.read(i, i.byte(swinst.OFF_FLT_PTR));
        if (flt != 0x00 and flt != 0xFF) return true;
        const wf = i.byte(swinst.OFF_FRAME1_WF);
        return wf & 0x08 != 0 or wf & 0xF0 == 0; // test bit, or no waveform
    }

    /// Does the coming row's note take the early road? A delayed one does
    /// not: it has its own row's ticks for that (`delayed`).
    fn comesEarly(self: *const HybridSid, vi: u8, in: *const TickIn) bool {
        const c = (in.ahead orelse return false)[vi];
        if (!in.tight and self.road[vi] == .none) return false;
        if (c.delay != 0) return false;
        const r = in.row[vi]; // the row of this very tick may name another
        const named = in.new_row and r.delay == 0 and r.ins != 0 and r.ins < 0x3F;
        return self.startsSilent(vi, c, if (named) r.ins else self.cur_ins[vi]);
    }

    /// Is an SDx note of this voice still to come?
    fn waits(self: *const HybridSid, vi: u8, in: *const TickIn) bool {
        return self.pend[vi].start_wait != 0 or (in.new_row and in.row[vi].delay != 0);
    }

    /// One tick of an SDx wait. TIGHT: a note that is silent at first starts
    /// one tick before the end of it — not on a row's last tick, because the
    /// next row takes a note that has waited that long.
    fn delayed(self: *HybridSid, vi: u8, in: *const TickIn, sink: *const Sink) ChainAction {
        const p = &self.pend[vi];
        if (!in.tight or p.start_wait != 1 or in.until == 1) return .tables_only;
        const cell = p.row_cell;
        if (!self.startsSilent(vi, cell, self.cur_ins[vi])) return .tables_only;
        p.* = .{};
        return self.startEarly(vi, cell, true, sink);
    }

    /// Start a note one tick before its own.
    fn startEarly(self: *HybridSid, vi: u8, cell: RowIn, is_delayed: bool, sink: *const Sink) ChainAction {
        self.begun[vi] = .{ .cell = cell, .delayed = is_delayed };
        self.starting = &self.begun[vi].?;
        defer self.starting = null;
        return self.dispatchCell(vi, cell, sink);
    }

    /// A note that started a tick ago is on its own tick now: tell of it.
    /// True when it is this row's cell. A row that is another by now (an
    /// edit in that one tick) is played as it stands.
    fn arrive(self: *HybridSid, vi: u8, in: *const TickIn) bool {
        const b = self.begun[vi] orelse return false;
        self.begun[vi] = null;
        if (!b.delayed and !(in.new_row and std.meta.eql(in.row[vi], b.cell))) return false;
        for (b.evs[0..b.n]) |ev| self.event(vi, ev);
        return !b.delayed;
    }

    /// HARDRST mirror (swplayer.hardRestartPhase): the guards read the
    /// UPCOMING row (the armed pending) — no HR on a portamento row
    /// (fx2 $03), a pending note-FX portamento (slidevib $FF), or
    /// legato (ifx $3F).
    fn hrPhase(self: *HybridSid, vi: u8, mask: u8, sink: *const Sink) ChainAction {
        const p = &self.pend[vi];
        if (p.note == 0) return .full; // no real note pending
        if (p.fx == 0x03) return .full; // portamento row
        const v = &self.chip.voices[vi];
        if (v.slidevib == 0xFF) return .full; // pending note-FX portamento
        if (p.ins == 0x3F) return .full; // legato
        // the compare chain leaves C for WRPITCH's un-normalized adc
        // DETUNER on a WF hold tick (player.asm: cpy #$03 on CURFX2,
        // then cpy #$3F when the ins column is nonzero — the HARDRST
        // carry quirk, cRSID-verified on the swplayer side)
        v.wr_carry = if (p.ins != 0) p.ins >= 0x3F else p.fx >= 0x03;
        const insnum = if (p.ins != 0 and p.ins < 0x3F) p.ins else self.cur_ins[vi];
        const upcoming = self.instrument(insnum) orelse return .tables_only;
        if (upcoming.byte(swinst.OFF_CTRL) & mask != 0) {
            if (v.hardRestartWith(upcoming, sink, vi)) return .none; // staccato
        }
        // note pending: vibrato/filter/pulse are skipped these frames
        return .tables_only;
    }

    /// TICK_2 mirror (swplayer.tick2): instrument select, note dispatch,
    /// row FX. Note-column FX ($60-$7E) have no dialect encoding — every
    /// one has an FX-column equivalent (the format decision); the IT
    /// off/fade/cut markers take their place.
    fn dispatchCell(self: *HybridSid, vi: u8, cell: RowIn, sink: *const Sink) ChainAction {
        const v = &self.chip.voices[vi];
        var ins_selected = false;
        if (cell.ins != 0 and cell.ins < 0x3F) {
            // $3F legato / $4x-$7F small-FX never select; out-of-pool
            // numbers still do (SW stores even out-of-range)
            self.cur_ins[vi] = cell.ins;
            ins_selected = true;
        }
        const inst_ = self.instrument(self.cur_ins[vi]) orelse {
            // no instrument yet: FX still run, then waveform write only
            self.insPtFx(vi, cell, sink);
            v.writeWaveOnly(sink, vi);
            return .none;
        };
        v.inst = inst_;

        switch (cell.note) {
            0 => { // empty note column
                self.insPtFx(vi, cell, sink);
                return .full;
            },
            NOTE_OFF, NOTE_FADE => { // SW $7E: gate off, then the row FX
                self.event(vi, .{ .kind = .note_off, .a = cell.note });
                v.gateOff(&self.chip, vi);
                self.insPtFx(vi, cell, sink);
                return .full;
            },
            NOTE_CUT => {
                // forced cut: mask the gate directly, release tables skipped
                self.event(vi, .{ .kind = .note_off, .a = cell.note });
                v.ptn_gate = 0xFE;
                v.wf_ghost &= 0xFE;
                self.insPtFx(vi, cell, sink);
                return .full;
            },
            else => {
                if (cell.note > 120) return .full; // unknown marker
                // real note: DPITCH first — it is also the porta target
                const swn = mapNote(cell.note);
                v.dpitch = swn +% inst_.byte(swinst.OFF_OCTAVE);
                // before the roads part: every one of them plays this note
                self.event(vi, .{ .kind = .note_on, .a = cell.note, .b = cell.ins });
                if (cell.fx == 0x03) { // tone portamento row: no sound init
                    self.insPtFx(vi, cell, sink); // (big-FX $03 sets slidevib/speed)
                    v.writeWaveOnly(sink, vi);
                    return .none;
                }
                if (v.slidevib == 0xFF) { // note-FX portamento pending: glide
                    v.slidevib = 0x83; // keep the precomputed default speed
                    self.insPtFx(vi, cell, sink);
                    v.writeWaveOnly(sink, vi);
                    return .none;
                }
                if (cell.ins == 0x3F) { // legato: max-speed slide, no retrigger
                    v.freqmod_hi = 0x7F;
                    v.slidevib = 0x83;
                    self.insPtFx(vi, cell, sink);
                    v.writeWaveOnly(sink, vi);
                    return .none;
                }
                v.noteStart(&self.chip, sink, vi, swn, 0, inst_, ins_selected);
                self.insPtFx(vi, cell, sink);
                v.writeWaveOnly(sink, vi);
                return .none; // no tables on the note-start frame
            },
        }
    }

    // ------------------------------------------------------------- row FX
    // Hybrid-local mirrors of swplayer's INSPTFX / SMALPFX / big-FX
    // dispatch (player.asm 3179-3211 / 3249-3426 / 3483-3801) over the
    // shared SwVoice/SwChip state. Deviations, all deliberate:
    // - $10-$15 tempo family + $1D/$1E delays: EXCLUDED — IT owns time.
    // - small $Ax main volume: no seq_volu shadow (the hybrid has no
    //   orderlist tick-0 restore to defend against).
    // - chords ($07 big / $7x small) run verbatim; without a project
    //   chord table the default single-return data keeps them inert.

    /// INSPTFX mirror: instrument-column small-FX, then the FX column.
    /// The ring hears each byte the driver runs (XXI.d): the ins
    /// column's small-FX as itself, the FX column's byte with its value.
    fn insPtFx(self: *HybridSid, vi: u8, cell: RowIn, sink: *const Sink) void {
        if (cell.ins >= 0x40) {
            self.event(vi, .{ .kind = .effect, .a = cell.ins });
            self.smallFx(vi, cell.ins, sink);
        }
        if (cell.fx == 0) return;
        self.event(vi, .{ .kind = .effect, .a = cell.fx, .b = cell.val });

        if (cell.fx >= 0x20) {
            self.smallFx(vi, cell.fx, sink);
        } else {
            self.bigFx(vi, cell.fx, cell.val, sink);
        }
    }

    /// SMALPFX mirror.
    fn smallFx(self: *HybridSid, vi: u8, fx: u8, sink: *const Sink) void {
        const v = &self.chip.voices[vi];
        const x: u8 = fx & 0x0F;
        switch (fx >> 4) {
            0x2, 0x3, 0x5, 0x6 => v.envNibble(sink, vi, fx), // attack, decay, sustain, release
            0x4 => v.wf_ghost = (x << 4) | (v.wf_ghost & 0x0F), // waveform
            0x7 => { // chord select
                v.cur_chord = x;
                v.chord_pos = self.chip.chordBase(x);
            },
            0x8 => vibAmpFx(v, x), // vibrato amplitude
            0x9 => v.vib_frequ = x *% 2, // vibrato rate only
            0xA => self.chip.main_vol = x, // main volume
            0xB => self.chip.flt_band = x << 4, // filter band
            0xC => { // chord/arp speed + instant step
                v.arp_sped = x;
                v.arp_scnt = 0xFF;
            },
            0xD => v.detuner = x *% 8, // detune
            0xE => {}, // $Ex ctrl-nibble: dead code in the real player
            0xF => self.chip.reso_nib = x << 4, // resonance
            else => {},
        }
    }

    /// VIBAMFX mirror: amplitude from the FX, rate from the instrument,
    /// type restored from ctrl (FORCVIB); delay NOT reloaded.
    fn vibAmpFx(v: *swv.SwVoice, amp: u8) void {
        const inst_ = v.inst orelse return;
        v.slidevib = inst_.byte(swinst.OFF_CTRL) & 0x30; // FORCVIB
        const rate = inst_.byte(swinst.OFF_VIB) & 0x0F;
        v.setVibr((amp << 4) | rate);
    }

    /// Big-FX mirror. $17-$1B alias $1C exactly like the real player —
    /// the dialect's $17 escape only ever carries $20+ bytes, so no
    /// vocabulary is shadowed.
    fn bigFx(self: *HybridSid, vi: u8, fx: u8, val: u8, sink: *const Sink) void {
        const v = &self.chip.voices[vi];
        switch (fx) {
            0x01 => { // pitch slide up (calculated)
                v.slidevib = 0x81;
                v.setFmod(val);
            },
            0x02 => { // pitch slide down
                v.slidevib = 0x82;
                v.setFmod(val);
            },
            0x03 => { // tone portamento
                v.slidevib = 0x83;
                v.setFmod(val);
            },
            0x04 => v.wf_ghost = val, // waveform-control raw
            0x05 => v.writeAd(sink, vi, val), // AD raw
            0x06 => v.writeSr(sink, vi, val), // SR raw
            0x07 => { // chord select (full byte)
                v.cur_chord = val;
                v.chord_pos = self.chip.chordBase(val);
            },
            0x08 => { // vibrato amplitude + rate
                if (v.inst) |i| v.slidevib = i.byte(swinst.OFF_CTRL) & 0x30;
                v.setVibr(val);
            },
            0x09 => v.wft_pos = swv.tableRow(val, swinst.WF_TABLE), // WF table jump
            0x0A => if (v.inst) |i| { // PW table jump
                v.pwt_pos = swv.tableRow(val, i.byte(swinst.OFF_PW_PTR));
                v.pweep_cnt = 0;
            },
            0x0B => if (v.inst) |i| { // filter table jump (no ctrl check)
                self.chip.flt_posi = swv.tableRow(val, i.byte(swinst.OFF_FLT_PTR));
                self.chip.cwep_cnt = 0;
            },
            0x0C => { // chord/arp speed
                v.arp_sped = val;
                v.arp_scnt = 0xFF;
            },
            0x0D => v.detuner = val,
            0x0E => v.pw_hi = val & 0x0F, // PW bits 8-11 (low 8 keep)
            0x0F => self.chip.ctf_hi = val, // cutoff high byte
            0x10...0x15 => {}, // tempo family: IT owns time (M8a covenant)
            0x16 => v.slidevib = val & 0x30, // vibrato type
            0x17...0x1C => self.chip.flshift = val, // $17-$1B alias $1C
            0x1D, 0x1E => {}, // track/note delay: EXTRA player only
            0x1F => { // raw $D417
                self.chip.fswitch = val & 0x0F;
                self.chip.reso_nib = val & 0xF0;
            },
            else => {},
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
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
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

// s117 (m64: "we often see no note flashes on notes ... in SID/SWM
// columns with instrument effect L="). The UI's note counter counts
// NOTES, not gate starts: a legato tie ($3F) and a tone-portamento row
// ($03) both put a note in the column without re-triggering the
// envelope, and both must flash. A bare row, a note-column FX and a
// gate-off must not.
test "note_trig counts notes, not gates: L= and a porta row tick it" {
    const gpa = std.testing.allocator;
    var pool = [_]swinst.SwInstrument{try loadBassDrum(gpa)};
    var cap = CaptureSink{};
    var h = HybridSid{ .pool = &pool };
    h.write_fn = CaptureSink.writeFn;
    h.write_ctx = &cap;
    const trig = &h.note_trig[0];

    var in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1 }; // a plain start
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 1), trig.load(.monotonic));

    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 63, .ins = 0x3F }; // L= legato: no retrigger, a note
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 2), trig.load(.monotonic));

    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 65, .fx = 0x03, .val = 0x10 }; // porta row: slides there, a note
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 3), trig.load(.monotonic));

    in = TickIn{ .new_row = true }; // an empty row: nothing
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 3), trig.load(.monotonic));

    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = NOTE_OFF }; // a gate-off: not a note
    h.tick(&in);
    try std.testing.expectEqual(@as(u8, 3), trig.load(.monotonic));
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

const StreamCap = struct {
    recs: std.ArrayList(u16) = .{}, // addr<<8 | val, in write order
    gpa: std.mem.Allocator,
    fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
        const self: *StreamCap = @ptrCast(@alignCast(ctx));
        self.recs.append(self.gpa, (@as(u16, addr) << 8) | val) catch @panic("oom");
    }
};

test "excluded FX family is inert: tempo/delay bytes leave the stream unchanged" {
    // The M8a covenant made executable: big-FX $10-$15 and $1D/$1E on SD
    // rows must change NOTHING — two drivers, one fed the excluded bytes,
    // must emit byte-identical register streams.
    const gpa = std.testing.allocator;
    var pool = [_]swinst.SwInstrument{try loadBassDrum(gpa)};

    var caps = [2]StreamCap{ .{ .gpa = gpa }, .{ .gpa = gpa } };
    defer for (&caps) |*c| c.recs.deinit(gpa);
    var hs: [2]HybridSid = undefined;
    for (&hs, 0..) |*h, k| {
        h.* = .{ .pool = &pool, .write_fn = StreamCap.writeFn, .write_ctx = &caps[k] };
    }

    const excluded = [_][2]u8{
        .{ 0x10, 0x03 }, .{ 0x11, 0x64 }, .{ 0x12, 0x01 }, .{ 0x13, 0x05 },
        .{ 0x14, 0x64 }, .{ 0x15, 0x01 }, .{ 0x1D, 0x02 }, .{ 0x1E, 0x03 },
    };
    for (&hs, 0..) |*h, k| {
        var in = TickIn{ .new_row = true };
        in.row[0] = .{ .note = 61, .ins = 1 };
        h.tick(&in);
        for (excluded) |ex| {
            var t: usize = 0; // speed 4: three plain chain ticks per row
            while (t < 3) : (t += 1) h.tick(&.{});
            in = TickIn{ .new_row = true };
            if (k == 1) in.row[0] = .{ .fx = ex[0], .val = ex[1] };
            h.tick(&in);
        }
    }
    try std.testing.expect(caps[0].recs.items.len > 50);
    try std.testing.expectEqualSlices(u16, caps[0].recs.items, caps[1].recs.items);
}

test "SDx defer carries the FX: AD override lands at the delayed dispatch" {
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

    // row with SDx delay 2 + big-FX $05 (AD raw $AA): nothing at the row
    // tick or the first wait tick, the whole cell (note + FX) two later
    in = TickIn{ .new_row = true };
    in.row[0] = .{ .note = 61, .ins = 1, .fx = 0x05, .val = 0xAA, .delay = 2 };
    h.tick(&in);
    try std.testing.expect(cap.regs[5] != 0xAA);
    h.tick(&.{}); // wait tick 1
    try std.testing.expect(cap.regs[5] != 0xAA);
    h.tick(&.{}); // wait tick 2: dispatch — noteStart ADSR, then FX over it
    try std.testing.expectEqual(@as(u8, 0xAA), cap.regs[5]);
}

test "TIGHT's rule: which instruments make no tone in a note's first tick" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/arp-major.swi", 4096);
    defer gpa.free(bytes);
    var pool = [_]swinst.SwInstrument{try swinst.parseSwiFile(bytes)};
    const i = &pool[0]; // WF1 $09, no filter program
    const h = HybridSid{ .pool = &pool };
    const note = RowIn{ .note = 61, .ins = 1 };
    const flt = i.byte(swinst.OFF_FLT_PTR);
    try std.testing.expectEqual(@as(u8, 0xFF), i.byte(flt));
    const Case = struct { wf: u8, on: bool = true, flt: ?u8 = null, early: bool };
    for ([_]Case{
        .{ .wf = 0x09, .early = true }, // gate and test bit
        .{ .wf = 0x00, .early = true }, // no waveform
        .{ .wf = 0x01, .early = true },
        .{ .wf = 0x81, .early = false }, // a tone at once
        .{ .wf = 0x11, .early = false },
        .{ .wf = 0x19, .early = true }, // a waveform under the test bit
        .{ .wf = 0x11, .on = false, .early = true }, // WF1 switched off
        .{ .wf = 0x11, .flt = 0x9F, .early = true }, // a filter program of its own
        .{ .wf = 0x11, .flt = 0x00, .early = false }, // passive: another voice's filter
        .{ .wf = 0x09, .flt = 0x00, .early = true },
    }) |c| {
        i.data[swinst.OFF_FRAME1_WF] = c.wf;
        i.data[swinst.OFF_CTRL] = (i.data[swinst.OFF_CTRL] & ~@as(u8, 8)) | @as(u8, if (c.on) 8 else 0);
        i.data[flt] = c.flt orelse 0xFF;
        try std.testing.expectEqual(c.early, h.startsSilent(0, note, 0));
        try std.testing.expectEqual(c.early, h.startsSilent(0, .{ .note = 61 }, 1)); // no number: the voice's own
    }
    // no note to start, or none that starts anew
    i.data[swinst.OFF_FRAME1_WF] = 0x09;
    for ([_]RowIn{
        .{},
        .{ .ins = 1 },
        .{ .note = NOTE_OFF, .ins = 1 },
        .{ .note = NOTE_CUT },
        .{ .note = NOTE_FADE },
        .{ .note = 61, .ins = 1, .fx = 0x03 },
        .{ .note = 61, .ins = 0x3F },
        .{ .note = 61, .ins = 9 },
    }) |c| try std.testing.expect(!h.startsSilent(0, c, 1));
}
