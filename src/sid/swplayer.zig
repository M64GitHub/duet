//! SID-Wizard song transport — the 50 Hz player ported from player.asm
//! (NORMAL semantics), driving SwVoice/SwChip over a loaded SwModule.
//!
//! The row/tick machine (DOTRACK 1333-1384): SPDCNT counts ticks
//! 0..tempo-1 per row; tick 0 fetches the row (+ hard-restart phase for
//! ctrl bit1), tick 1 pre-advances the pattern position / walks the
//! orderlist (+ HR phase for bit0), tick 2 starts the note and runs the
//! row FX, later ticks run the continuous chain. In multispeed tunes
//! (header fspeed 2..8) the extra calls run tickMulti per voice.
//!
//! ONE TO FOUR CHIPS. A .sws/.swt/.swq is the same transport with more
//! tracks: CHN_AMOUNT = 3 * SID_AMOUNT, track t drives chip t/3 voice
//! t%3, and the 6502 keeps almost everything PER CHIP — its own filter
//! program and filter-controller track (flprog1..4), its own main
//! volume (SEQVOL2/3/4 in SEQ_FX, player.asm 3021-3038), its own
//! $D415-$D418 block (COMMONREGS 1143-1215). That is exactly SwChip, so
//! the multi-SID player is an ARRAY of the chip we already had. What is
//! genuinely global: the orderlist/pattern/tempo machinery, and the
//! dispatch ORDER — voice 3 of every chip, then voice 2 of every chip,
//! then voice 1 (player.asm 964-1004), because the leftmost-wins filter
//! takeover is a race among a chip's OWN three voices.
//!
//! Owned by the audio thread once playback starts; UI talks through the
//! atomics only (playing / reset_request / track_pub).

const std = @import("std");
const swmod = @import("swmod.zig");
const swinst = @import("swinst.zig");
const swv = @import("swvoice.zig");

const MAXINSTAMOUNT = 37; // 1-SID maxinstamount (SWM-spec.src)
const VOICES = swmod.VOICES;
const MAX_TRACKS = swmod.MAX_TRACKS;
const MAX_CHIPS = swmod.MAX_CHIPS;

const Track = struct {
    seq_idx: usize = 0, // which module sequence this track walks
    seq_pos: u8 = 0, // SEQPOS (index of the current entry)
    cur_ptn: u8 = 1, // CURPTN (1-based pattern number)
    ptn_pos: u8 = 0, // PTNPOS as a ROW index into rows_data (the 6502
    // walked stream bytes; decoded rows fetch identically — tick 1
    // advances to the next row, pattern end = one past the last row)
    row: u8 = 0, // musical row (for UI; not 6502 state)
    // PTNPOS is a BYTE position and tick 0 leaves it on the LAST BYTE of the
    // row it read; the step past it is tick 1's. A track whose tempo gives it
    // no tick 1 (0 or 1) therefore reads that last byte again as a new row's
    // first — an instrument number becomes a note. These four carry it.
    read: bool = false, // tick 0 has read a row, no tick 1 has stepped on
    ptn_k: u8 = 0, // the byte in row ptn_pos: where a read starts / ended
    mid: bool = false, // the read did not start on a row's first byte
    pack_cnt: u8 = 0, // PACKCNT, for a packed rest met on such a read
    spd_cnt: u8 = 0, // SPDCNT
    tmp_base: u8 = 0, // TMPBASE (index into the assembled tempo table)
    tmp_pos: u8 = 0, // TMPPOS
    cur_not: u8 = 0, // CURNOT
    cur_ifx: u8 = 0, // CURIFX
    cur_fx2: u8 = 0, // CURFX2
    cur_val: u8 = 0, // CURVAL
    cur_ins: u8 = 0, // CURINS (1-based; 0 = none selected yet — INITER
    // zeroes it and CNTPLAY skips the whole voice chain until a pattern
    // selects one: "ONLY PERFORM CNTPLAY IF THERE'S ANY INSTRUMENT
    // SELECTED", player.asm 2058-2061. Defaulting to 1 ran instrument
    // 1's header bytes as table programs before the first note.)
    transp: u8 = 0, // TRANSP (2's compl, applied to notes)
    transp2: u8 = 0, // TRANSP2 (delay shadow from orderlist FX)
    seq_tempo: u8 = 0, // SEQTEMPO (delayed track tempo, 0 = none)
    halted: bool = false, // $FE reached

    // ---- UI latches (audible-position reporting; not 6502 state).
    // row/cur_ptn/seq_pos pre-advance at tick 1 (pattern-end lookahead)
    // while the fetched row's notes only DISPATCH at tick 2 — publishing
    // them raw put the SW playhead a full row ahead of what you HEAR
    // (m64's co-play report; standalone SWM had it too). tick 0 latches
    // the fetch-time values, tick 2 promotes them to the ui_* fields the
    // snapshot publishes — the playhead now flips exactly on note start.
    fetch_row: u8 = 0,
    fetch_ptn: u8 = 1,
    fetch_seq: u8 = 0,
    ui_row: u8 = 0,
    ui_ptn: u8 = 1,
    ui_seq: u8 = 0,

    /// To a row's first byte (PTNPLAY's `ldy #0`, tick 1's step).
    fn seekRow(t: *Track, r: u8) void {
        t.ptn_pos = r;
        t.row = r;
        t.ptn_k = 0;
        t.mid = false;
        t.read = false;
    }

    /// READROW..SETPPOS (1424-1498): the row tick 0 plays. Rows on the grid
    /// come decoded; a read that starts inside one goes byte by byte.
    fn readRow(t: *Track, rows: []const swmod.Row) swmod.Row {
        if (t.pack_cnt != 0) { // PACKNOP: counting, nothing is read
            t.pack_cnt -= 1;
            t.read = true;
            return .{};
        }
        if (t.read) { // no tick 1 since: again from the last byte
            if (!t.mid and t.ptn_pos < rows.len and swmod.rowIsRest(rows[t.ptn_pos])) {
                t.ptn_pos = swmod.restAgain(rows, t.ptn_pos);
                t.row = t.ptn_pos;
                return .{};
            }
            t.mid = true;
        }
        t.read = true;
        if (t.mid) return t.readBytes(rows);
        // degenerate zero-row pattern: the byte-walk read the $FF
        // terminator as row bytes ($7F note, $7F ins, $FF fx)
        if (t.ptn_pos >= rows.len) return .{ .note = 0x7F, .ins = 0x7F, .fx = 0xFF };
        const r = rows[t.ptn_pos];
        t.ptn_k = @intCast(swmod.rowBytes(r).n - 1);
        return r;
    }

    fn readBytes(t: *Track, rows: []const swmod.Row) swmod.Row {
        var out = swmod.Row{};
        const b1 = t.byteAt(rows);
        if (b1 >= 0x70 and b1 <= 0x77) { // a packed rest: $70 = 2 rows
            t.pack_cnt = b1 - 0x6E - 1; // this one is played
            return out;
        }
        out.note = b1 & 0x7F;
        if (b1 & 0x80 == 0) return out;
        t.stepByte(rows);
        const b2 = t.byteAt(rows);
        out.ins = b2 & 0x7F;
        if (b2 & 0x80 == 0) return out;
        t.stepByte(rows);
        out.fx = t.byteAt(rows);
        if (out.fx & 0xE0 != 0) return out;
        t.stepByte(rows);
        out.val = t.byteAt(rows);
        return out;
    }

    /// The pattern's byte at the position; behind the last row its $FF.
    fn byteAt(t: *const Track, rows: []const swmod.Row) u8 {
        if (t.ptn_pos >= rows.len) return 0xFF;
        const e = swmod.rowBytes(rows[t.ptn_pos]);
        return e.b[@min(t.ptn_k, e.n - 1)];
    }

    fn stepByte(t: *Track, rows: []const swmod.Row) void {
        if (t.ptn_pos >= rows.len) return;
        const r = rows[t.ptn_pos];
        if (t.ptn_k + 1 < swmod.rowBytes(r).n) {
            t.ptn_k += 1;
        } else {
            // a packed rest is ONE byte however many rows it stands for
            t.ptn_pos = if (swmod.rowIsRest(r)) swmod.restSpan(rows, t.ptn_pos)[1] else t.ptn_pos +| 1;
            t.ptn_k = 0;
        }
    }
};

/// What a track's tick decided the voice chain should do this call
/// (the scheduling matrix from the research).
const ChainAction = enum { full, tables_only, none };

/// One track's published position, for the UI's playhead. The old u64
/// snapshot packed three tracks and was already 63 bits full — twelve
/// tracks do not fit any single word, so each track publishes its own.
pub const TrackPub = packed struct(u32) {
    ptn: u8 = 1, // 1-based pattern number
    row: u8 = 0,
    seq: u8 = 0, // orderlist position
    halted: bool = false,
    /// **WHICH SUBTUNE THIS TRACK IS IN** (s78). A `$FF $8x` rewrites
    /// ONE channel's orderlist pointer — SID-Wizard's own `SETSEQA` is
    /// commented *"SET SEQUENCE ON ONE TRACK (USED BY SUBTUNE-JUMP
    /// FX)"* — so the tracks can genuinely be in different subtunes at
    /// once, and the order face has to be able to ASK before it draws
    /// one of them. (No SW 1.97 example does it: 10 of 102 modules have
    /// subtunes, all 10 jump every track together. DUET can now make
    /// subtunes, so its users can be the first.) Five bits out of the
    /// seven that were spare — `MAX_SUBTUNES` is 32.
    sub: u5 = 0,
    _pad: u2 = 0,
};

/// XXI.d — what the ring hears from a SID-Wizard track: the SW numbers
/// (a 1-based phrase, the orderlist position) and the dialect's bytes.
pub const EvKind = enum(u8) { row, note_on, note_off, effect };
pub const Ev = struct { kind: EvKind, track: u8, ptn: u8, row: u8, seq: u8, a: u8 = 0, b: u8 = 0 };
pub const EventFn = *const fn (ctx: *anyopaque, ev: Ev) void;

pub const SwPlayer = struct {
    module: *const swmod.SwModule,
    /// One per SID the module names; chips past n_chips stay untouched.
    chips: [MAX_CHIPS]swv.SwChip = @splat(.{}),
    tracks: [MAX_TRACKS]Track = @splat(.{}),
    subtune: u8 = 0,
    /// Cached from the module so the audio thread's inner loops read a
    /// plain field instead of chasing module -> layout every tick.
    n_chips: usize = 1,
    n_tracks: usize = VOICES,

    /// Assembled TEMPOTBL: [0,1] main pair, then one pair PER TRACK,
    /// then the module's tempo programs at tempoProgs(). The program
    /// base moves with the chip count — RESTEMP = TEMPOTBL + (2 +
    /// 2*CHN_AMOUNT), settings.cfg:503 — so it is 8 for 1SID and 14 for
    /// 2SID, not a constant.
    tempo_tbl: [2 + 2 * MAX_TRACKS + 128]u8 = @splat(6),
    /// SEQVOLU shadow, applied at tick 0 — PER CHIP, because SEQ_FX's
    /// volume case picks SEQVOL2/3/4 by the track's chip (player.asm
    /// 3021-3038) and each SID has its own $D418 volume nibble.
    seq_volu: [MAX_CHIPS]u8 = @splat(0x0F),
    call_no: u32 = 0, // player calls since INITER (diagnostics)
    /// frCount (exporter.asm 1457): counts calls, and the call that makes
    /// it REACH fspeed is the full player tick — so the sub-calls come
    /// FIRST. See callUngated.
    mul_cnt: u8 = 0,

    /// PLAYERZP, the zero-page pointer every `lda (PLAYERZP),y` goes
    /// through — ONE for all voices. A track that has an instrument loads
    /// it first and never notices; a track that has none yet does not
    /// (LEGATOO jumps past the load), so its row FX read through whatever
    /// the voice before it left there. See `leaveZp`, tick2.
    zp: *const swinst.SwInstrument = &swinst.DEAD_RAM,

    // UI control (audio thread reads, UI writes)
    playing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// LIVE TEMPO EDITS (s80, the tempo pane): `tempo_tbl` is a
    /// SNAPSHOT taken at setSubtune, so an edited module is inaudible
    /// until the next reset — unless the UI raises one of these after
    /// publishing (bytes first, flag last — the s45 rule). The refresh
    /// runs on the AUDIO thread at a call boundary. Two flags because
    /// the two halves stomp differently: re-copying the pairs would
    /// overwrite tempo state the $10-$15 FX wrote, so a programs-only
    /// edit must leave them alone.
    tempo_progs_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    tempo_pair_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// F6's PATTERN TRANSPORT (s25): the UI writes `pattern_req` — one
    /// 1-based pattern number per track — then release-stores the flag;
    /// the drain acq_rel-swaps the flag before reading the payload, so
    /// the array is visible when it matters (a rewrite racing a drain
    /// mixes two valid requests for one call, which the next drain
    /// settles). In PATTERN MODE each track loops its own pattern at
    /// its own length — polymetric, exactly what free tracks already do
    /// — and the orderlists are never consulted. Any full reset (F5,
    /// F8, a subtune change) leaves the mode.
    pattern_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pattern_req: [MAX_TRACKS]u8 = @splat(1),
    /// ... and the row they begin at, the first time. A track whose pattern is shorter begins where
    /// it would stand after that many rows.
    pattern_row: u8 = 0,
    /// F7's PLAY FROM A POSITION (s179, the SWM SONG face): the UI
    /// writes `seq_req` — ONE orderlist position for every track,
    /// SID-Wizard's Shift+SPACE (all play-marks on the cursor's row) —
    /// then release-stores the flag; the drain acq_rel-swaps it before
    /// it reads the byte (the `pattern_req` idiom, one byte wide).
    /// `startAt` is what the drain runs.
    seq_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    seq_req: u8 = 0,
    /// Audio-thread state: advanceSequence loops instead of walking.
    pattern_mode: bool = false,
    /// The rows are over (`releaseAll`): the voices go on, no track reads.
    released: bool = false,
    /// Per-track audible position (the ui_* latches, not the raw
    /// counters — those pre-advance a full row before the sound).
    track_pub: [MAX_TRACKS]std.atomic.Value(u32) =
        @splat(std.atomic.Value(u32).init(0)),
    /// The PLAYING subtune of track 0 (seq jumps move it).
    subtune_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Per-track NOTE TRIGGER counter (wraps) — the UI's note flash on
    /// the SW columns. Only a real note start bumps it (porta/legato
    /// glide without retriggering), so a flash means a note, not an
    /// envelope that happened to swing upward.
    note_trig: [MAX_TRACKS]std.atomic.Value(u8) =
        @splat(std.atomic.Value(u8).init(0)),
    /// XXI.d — THE EVENT RING's SW hook: a track's audible row, a note
    /// start, a note-column gate-off, an effect byte — told to whoever
    /// stamps it (the IT player under co-play, the Engine on the lane
    /// road). Null = nobody listens; `setSubtune` never touches it.
    event_fn: ?EventFn = null,
    event_ctx: *anyopaque = undefined,

    inline fn event(self: *const SwPlayer, ev: Ev) void {
        if (self.event_fn) |f| f(self.event_ctx, ev);
    }

    /// Which chip a track drives, and which of its three voices.
    pub inline fn chipOf(ti: usize) usize {
        return ti / VOICES;
    }
    pub inline fn voiceOf(ti: usize) u8 {
        return @intCast(ti % VOICES);
    }
    /// TRKTMPOS: 2, 4, 6, ... one pair per track (player.asm 502/2687).
    inline fn trkSlot(ti: usize) u8 {
        return @intCast(2 + 2 * ti);
    }
    /// RESTEMP — where the module's tempo programs begin.
    inline fn tempoProgs(self: *const SwPlayer) u8 {
        return @intCast(2 + 2 * self.n_tracks);
    }

    pub fn init(module: *const swmod.SwModule, subtune: u8) SwPlayer {
        var p = SwPlayer{
            .module = module,
            .n_chips = module.chips(),
            .n_tracks = module.tracks(),
        };
        for (p.chips[0..p.n_chips]) |*c| {
            c.chords = module.chords;
            c.chord_bases = module.chord_bases[0..];
        }
        p.setSubtune(subtune);
        return p;
    }

    /// INITER equivalent: reset all transport + voice state and prime
    /// each track's orderlist (initial seq-FX applied immediately).
    pub fn setSubtune(self: *SwPlayer, subtune: u8) void {
        const mod = self.module;
        const st: u8 = if (subtune < mod.subtuneCount()) subtune else 0;
        self.subtune = st;
        self.pattern_mode = false; // a full reset returns to the SONG
        self.released = false;
        self.n_chips = mod.chips();
        self.n_tracks = mod.tracks();
        self.chips = @splat(.{});
        for (self.chips[0..self.n_chips]) |*c| {
            c.chords = mod.chords;
            c.chord_bases = mod.chord_bases[0..];
            // the pitch table's overrun lands in player code, and which
            // code depends on CHN_AMOUNT (swtables.SEQFX)
            for (&c.voices) |*v| v.sid_amount = @intCast(self.n_chips);
        }
        self.seq_volu = @splat(0x0F);
        self.call_no = 0;
        self.mul_cnt = 0; // CIAINIT's `ldx #0 / stx frCount+1`, before INITER

        // main tempo pair from the subtune's funktempo bytes (verbatim:
        // bit7 on the left byte = single tempo that loops on slot 0)
        const pair = mod.subtune_tempos[st];
        self.tempo_tbl = @splat(6);
        self.tempo_tbl[0] = pair[0];
        self.tempo_tbl[1] = pair[1];
        // per-track slots start as copies of the main pair
        for (0..self.n_tracks) |ti| {
            const s = trkSlot(ti);
            self.tempo_tbl[s] = pair[0];
            self.tempo_tbl[s + 1] = pair[1];
        }
        const progs = self.tempoProgs();
        const plen = @min(mod.tempo_table.len, self.tempo_tbl.len - progs);
        @memcpy(self.tempo_tbl[progs .. progs + plen], mod.tempo_table[0..plen]);

        // LAST TRACK FIRST (INITPTN: `ldx #(CHN_AMOUNT-1)*7 ... sbc #7 /
        // bpl`): two orderlists that both open on a main volume leave the
        // LOWER track's (Ill_Savior: $AF on track 1, $A3 on track 2)
        var ti: usize = self.tracks.len;
        while (ti > 0) {
            ti -= 1;
            const t = &self.tracks[ti];
            t.* = .{ .seq_idx = if (ti < self.n_tracks)
                @as(usize, st) * self.n_tracks + ti
            else
                0 };
            if (ti < self.n_tracks) self.primeTrack(t) else t.halted = true;
        }
    }

    /// Walk initial orderlist entries: apply leading seq-FX and land on
    /// the first pattern number ("orderlist must not begin with $FE/$FF").
    fn primeTrack(self: *SwPlayer, t: *Track) void {
        const seq = self.module.sequences[t.seq_idx];
        var y: u8 = 0;
        var guard: u16 = 0;
        while (guard < 256) : (guard += 1) {
            const v = if (y < seq.len) seq[y] else 0xFE;
            if (v < 0x80) {
                t.cur_ptn = if (v == 0) 1 else v;
                t.seq_pos = y;
                t.seekRow(0);
                t.transp = t.transp2; // initial transpose applies at once
                // UI latches start at the same position (nothing fetched
                // or audible yet — show the first row of the first pattern)
                t.fetch_row = 0;
                t.ui_row = 0;
                t.fetch_ptn = t.cur_ptn;
                t.ui_ptn = t.cur_ptn;
                t.fetch_seq = t.seq_pos;
                t.ui_seq = t.seq_pos;
                return;
            }
            if (v == 0xFE or v == 0xFF) { // degenerate start
                t.halted = true;
                return;
            }
            self.seqFx(t, v);
            t.transp = t.transp2;
            y +%= 1;
        }
        t.halted = true;
    }

    /// PLAY FROM A POSITION (s179): INITER, then every track starts at
    /// orderlist entry `pos` of the current subtune instead of entry 0,
    /// row 00 — SID-Wizard's F2 after Shift+SPACE put every track's
    /// play-mark on one row. Position 0 IS the plain start.
    ///
    /// The entries BEFORE `pos` still count where they are orderlist FX
    /// — transpose, main volume, track tempo, the last of each winning —
    /// the way SW 1.97's F2 *"checks the orderlist for preceeding
    /// orderlist-effects"* (its ChangeLog). Pattern FX before `pos` are
    /// not replayed (SW's F2 does not either). From `pos` on the walk is
    /// the song's own (`advanceSequence`): an FX applies, a `$FF` jumps,
    /// a `$FE` halts — so a track whose list ENDS before `pos` does what
    /// it would do when the song got there: loop where its jump says, or
    /// stay silent. Indexes are BYTES, which is also the matrix's row
    /// number: the only two-byte entry is the `$FF` that ends a list.
    pub fn startAt(self: *SwPlayer, pos: u8) void {
        self.setSubtune(self.subtune);
        if (pos == 0) return;
        var ti: usize = self.n_tracks; // SW's F2 walks them in INITPTN's order
        while (ti > 0) {
            ti -= 1;
            const t = &self.tracks[ti];
            // a list that opens on its end primes halted, and a later
            // start cannot find anything in it either
            if (t.halted) continue;
            const seq = self.module.sequences[t.seq_idx];
            var y: usize = 0;
            while (y < pos) : (y += 1) {
                const v = if (y < seq.len) seq[y] else 0xFE;
                if (v == 0xFE or v == 0xFF) break; // the list ended first
                if (v >= 0x80) self.seqFx(t, v);
            }
            if (y == 0) continue; // unreachable past the halted guard
            // advanceSequence starts one past seq_pos
            t.seq_pos = @intCast(y - 1);
            self.advanceSequence(t);
            t.transp = t.transp2; // the start's transpose applies at once, as primeTrack's
            t.fetch_row = 0;
            t.ui_row = 0;
            t.fetch_ptn = t.cur_ptn;
            t.ui_ptn = t.cur_ptn;
            t.fetch_seq = t.seq_pos;
            t.ui_seq = t.seq_pos;
        }
    }

    /// Goes on where another one of the same module stands. What the program and this one tell
    /// each other (requests, positions, who hears the events) stays.
    pub fn takeOver(self: *SwPlayer, from: *const SwPlayer) void {
        inline for (.{ "chips", "tracks", "subtune", "n_chips", "n_tracks", "tempo_tbl", "seq_volu", "call_no", "mul_cnt", "zp", "released" }) |f|
            @field(self, f) = @field(from, f);
        self.pattern_mode = false;
    }

    fn tempoAt(self: *const SwPlayer, idx: u8) u8 {
        return self.tempo_tbl[@min(idx, self.tempo_tbl.len - 1)];
    }

    fn pattern(self: *const SwPlayer, num: u8) *const swmod.Pattern {
        const n: usize = if (num == 0) 1 else num;
        const idx = @min(n - 1, self.module.patterns.len - 1);
        return &self.module.patterns[idx];
    }

    /// NOBODY RENDERS (XXXV.4): two W## changed places, as in `HybridSid`.
    pub fn renumber(self: *SwPlayer, a: u8, b: u8, cells: bool) void {
        const bank = self.module.instruments;
        if (@max(a, b) >= bank.len) return;
        for (&self.chips) |*c| c.repoint(&bank[a], &bank[b]);
        self.zp = swinst.repointed(swinst.SwInstrument, self.zp, &bank[a], &bank[b]).?;
        if (!cells) return;
        for (&self.tracks) |*tr| {
            tr.cur_ins = swinst.renumbered(tr.cur_ins, a + 1, b + 1);
            tr.cur_ifx = swinst.renumbered(tr.cur_ifx, a + 1, b + 1);
        }
    }

    /// INSPTLO/INSPTHI[num]. Instrument numbers are 1-based, but SLOT 0
    /// IS NOT NULL: the exporter builds the pointer table by accumulating
    /// instrument sizes onto a running base, so entry 0 — "instrument 0
    /// unused" (editor.asm 256) — holds that base BEFORE the first size
    /// is added, i.e. the same address as entry 1. Verified identical in
    /// all 29 shipped .sid exports. It matters because two 6502 paths
    /// index this table with CURINS without checking it for zero (see
    /// hardRestartPhase / doTrack), so a virgin voice reads instrument 1.
    fn instrument(self: *const SwPlayer, num: u8) ?*const swinst.SwInstrument {
        const bank = self.module.instruments;
        if (bank.len == 0) return null;
        if (num == 0) return &bank[0]; // INSPT[0] = INSPT[1]
        // A NUMBER THE TUNE HAS NO INSTRUMENT FOR: INSPTLO[n] past its end
        // is INSPTHI's first bytes and INSPTHI[n] the pattern pointers', so
        // the pointer leads wherever those spell — nearly always RAM nobody
        // wrote, and a note on zeros is silent (Insidious: 7 instruments,
        // `08` on a row, $A81E). THE SLOT LAW gives every bank its 36 slots
        // from birth, so "no instrument" is a blank slot past the last
        // filled one: what the file will not hold, the player must not play.
        if (num > bank.len) return &swinst.DEAD_RAM;
        const slot = &bank[num - 1];
        if (slot.isBlank() and num > self.module.instrumentCount()) return &swinst.DEAD_RAM;
        return slot;
    }

    pub fn ended(self: *const SwPlayer) bool {
        for (self.tracks[0..self.n_tracks]) |*t| {
            if (!t.halted) return false;
        }
        return true;
    }

    // ------------------------------------------------------ player call

    /// One player call. Call this fspeed times per PAL frame; call 0 of
    /// each frame is the full player, the rest are multispeed sub-calls.
    pub fn playerCall(self: *SwPlayer, e: anytype) void {
        // pattern first, reset second: when both land in one call the
        // full reset (F5/F8 — the SONG) wins the tie
        if (self.pattern_request.swap(false, .acq_rel)) {
            self.setSubtune(self.subtune); // INITER: clean voices + tempos
            silence(self, e);
            self.pattern_mode = true;
            for (0..self.n_tracks) |t| {
                const tr = &self.tracks[t];
                const num = self.pattern_req[t];
                tr.cur_ptn = if (num == 0) 1 else num;
                const row: u8 = @intCast(self.pattern_row % @max(self.pattern(tr.cur_ptn).rows_data.len, 1));
                tr.seekRow(row);
                // a funktempo is where that many rows have brought it
                for (0..self.pattern_row) |_| {
                    if (self.tempoAt(tr.tmp_pos) & 0x80 != 0) tr.tmp_pos = tr.tmp_base else tr.tmp_pos +%= 1;
                }
                // a track whose orderlist opens degenerate ($FE first)
                // primes HALTED — but in pattern mode it has a real
                // pattern to loop, so it plays like everyone else
                tr.halted = false;
                tr.fetch_ptn = tr.cur_ptn;
                tr.ui_ptn = tr.cur_ptn;
                tr.fetch_row = row;
                tr.ui_row = row;
            }
        }
        // a position after a pattern loop in the same call wins over it
        // (the later verb); the full reset below still wins over both
        if (self.seq_request.swap(false, .acq_rel)) {
            self.startAt(self.seq_req);
            silence(self, e);
        }
        if (self.reset_request.swap(false, .acq_rel)) {
            self.setSubtune(self.subtune);
            silence(self, e);
        }
        // the tempo pane's live re-arm (s80): refresh the snapshot's
        // edited half only. After a request above these are duplicate
        // copies of what setSubtune just read — harmless by design.
        if (self.tempo_pair_dirty.swap(false, .acq_rel)) {
            const tempos = self.module.subtune_tempos;
            if (tempos.len != 0) {
                const pair = tempos[@min(self.subtune, tempos.len - 1)];
                self.tempo_tbl[0] = pair[0];
                self.tempo_tbl[1] = pair[1];
                for (0..self.n_tracks) |ti| {
                    const s = trkSlot(ti);
                    self.tempo_tbl[s] = pair[0];
                    self.tempo_tbl[s + 1] = pair[1];
                }
            }
        }
        if (self.tempo_progs_dirty.swap(false, .acq_rel)) {
            const progs = self.tempoProgs();
            const plen = @min(self.module.tempo_table.len, self.tempo_tbl.len - progs);
            @memcpy(self.tempo_tbl[progs .. progs + plen], self.module.tempo_table[0..plen]);
            // a SHRUNK table leaves stale bytes behind; repaint them
            // with the splat default so a stale TMPPOS reads tempo 6,
            // never last week's groove
            @memset(self.tempo_tbl[progs + plen ..], 6);
        }
        if (!self.playing.load(.acquire)) return;
        self.callUngated(e);
    }

    /// One transport call regardless of the playing gate or reset drain.
    /// M8 co-playback pre-rolls the lead ticks (fetch/HR) through this so
    /// note-starts land ON tracker row ticks (see main.zig).
    ///
    /// WHICH CALL IS THE FULL TICK is the exported player's own counter
    /// (exporter.asm 1457-1471, the CIA dispatcher the .sid exports run):
    ///
    ///     CIAINIT ldx #$00 / stx frCount+1 / jmp inisub
    ///     CIAPLAY inc frCount+1 / lda frCount+1 / cmp FRAME_SPD
    ///             beq + / jmp mulpsub
    ///           + lda #0 / sta frCount+1 / jmp playsub
    ///
    /// frCount starts at 0 and is incremented BEFORE the compare, so the
    /// full player is the LAST call of each group of fspeed and the first
    /// fspeed-1 calls after INITER are multispeed sub-calls. That phase is
    /// not cosmetic: MULCNTP runs the WF chain on voices that have never
    /// played a note (see tickMulti), so a player that starts with the
    /// full tick is one FRAME behind the C64 from its first call — which
    /// is the "oracle init lead" HISTORY s20 blamed for lenore's 49
    /// points. The reference's own one-call head start is cRSID's, not the
    /// tune's: FrameCycleCnt starts at 0, so its first play call happens
    /// one FrameCycles period in (probe: PC=$1003 first reached at sample
    /// 958 = call 1), which is why --swm-trace numbers calls from 1.
    pub fn callUngated(self: *SwPlayer, e: anytype) void {
        // re-read the chord slice each call (IV.4): its buffer is
        // capacity-backed so the pointer never moves — a torn read
        // beside an immortal ptr is one of the two valid lengths (the
        // pattern-table argument) — and LIVE chord edits stay audible
        // without waiting for the next transport reset
        // ... and with it what an instrument read runs on into past its
        // end (SwChip.banks): the bank, the chords, TEMPOTBL as it stands
        const tempo_len = @min(self.tempoProgs() + self.module.tempo_table.len, self.tempo_tbl.len);
        for (self.chips[0..self.n_chips]) |*c| {
            c.chords = self.module.chords;
            c.banks = .{ self.module.instruments, &.{} };
            c.tempo = self.tempo_tbl[0..tempo_len];
        }
        self.call_no +%= 1;
        self.mul_cnt +%= 1;
        if (self.mul_cnt >= self.module.header.fspeed) {
            self.mul_cnt = 0;
            self.fullTick(e);
        } else {
            // Multispeed sub-call: the dispatcher's counter `cmp` leaves
            // C=0, then C chains voice-to-voice through each WRPITCH tail
            // (MULCNTP/jsr/ldx touch no flags) — Q-1 "caller-dependent".
            // The chain follows the same voice-major order as the full
            // tick (MULPLY 1248-1290: ch3, ch6, ch2, ch5, ch1, ch4), so
            // on a 2SID rig the carry crosses CHIPS, not just voices.
            var carry = false;
            var vi: i8 = VOICES - 1;
            while (vi >= 0) : (vi -= 1) {
                for (0..self.n_chips) |c| {
                    const v: u8 = @intCast(vi);
                    const chip = &self.chips[c];
                    const sink = self.sinkFor(e, c);
                    chip.voices[v].wr_carry = carry;
                    // MULCNTP's only guard is ARPSCNT's note-frame-1 bit
                    // (1298-1299); `ldy CURINS,x / lda INSPTLO,y` follows
                    // with no test for zero, so a virgin voice runs the
                    // chain over instrument 0 = instrument 1, exactly like
                    // HRENDER below.
                    const ins_ = self.instrument(self.tracks[c * VOICES + v].cur_ins);
                    chip.voices[v].tickMulti(chip, &sink, v, ins_);
                    carry = chip.voices[v].wr_carry;
                }
            }
            for (0..self.n_chips) |c| {
                const sink = self.sinkFor(e, c);
                self.chips[c].writeCommon(&sink);
            }
        }
        self.publishSnapshot();
    }

    /// A write sink bound to one chip — the same engine, a different SID
    /// index, which is all "chip 2's $D404" means on our side.
    inline fn sinkFor(self: *const SwPlayer, e: anytype, chip: usize) SinkFor(std.meta.Child(@TypeOf(e))) {
        _ = self;
        return .{ .e = e, .sid = chip };
    }

    fn publishSnapshot(self: *SwPlayer) void {
        // the ui_* latches, not the raw counters: the raw row/ptn/seq
        // pre-advance a full row before the audio (see Track's latches)
        for (self.tracks[0..self.n_tracks], 0..) |*t, i| {
            const pub_val = TrackPub{
                .ptn = t.ui_ptn,
                .row = t.ui_row,
                .seq = t.ui_seq,
                .halted = t.halted,
                .sub = @intCast(@min(t.seq_idx / self.n_tracks, 31)),
            };
            self.track_pub[i].store(@bitCast(pub_val), .release);
        }
        self.subtune_pub.store(
            @intCast(@min(self.tracks[0].seq_idx / self.n_tracks, 15)),
            .release,
        );
    }

    /// What the UI should draw for track `ti` (zeroed for a track this
    /// module does not have).
    pub fn trackPub(self: *const SwPlayer, ti: usize) TrackPub {
        if (ti >= self.n_tracks) return .{};
        return @bitCast(self.track_pub[ti].load(.acquire));
    }

    fn fullTick(self: *SwPlayer, e: anytype) void {
        // 6502 channel order (player.asm 964-1004): voice 3 of every
        // chip, then voice 2 of every chip, then voice 1 — VOICE-major,
        // because "leftmost wins" filter takeover is decided among one
        // chip's own three voices, and each chip resolves it separately.
        // the player saves the caller's two zero-page bytes and does not
        // clear them, so the first voice inherits the CALLER's pointer:
        // nothing a module knows — RAM nobody wrote
        self.zp = &swinst.DEAD_RAM;
        var vi: i8 = VOICES - 1;
        while (vi >= 0) : (vi -= 1) {
            for (0..self.n_chips) |c| {
                self.doTrack(@intCast(c * VOICES + @as(usize, @intCast(vi))), e);
            }
        }
        for (0..self.n_chips) |c| {
            const sink = self.sinkFor(e, c);
            self.chips[c].writeCommon(&sink);
        }
    }

    /// XXXV.5b — the tail of an export: a gate-off on every track, as a `$7E`
    /// in its note column, and no row after it. The tables and the releases
    /// run on. Not SID-Wizard's: its tunes loop. Once; a start takes it back.
    pub fn releaseAll(self: *SwPlayer) void {
        if (self.released) return;
        self.released = true;
        for (self.tracks[0..self.n_tracks], 0..) |*t, ti| {
            // (a virgin voice has no gate to take away: tick 2's own test)
            if (t.cur_ins == 0) continue;
            const chip = &self.chips[chipOf(ti)];
            chip.voices[voiceOf(ti)].gateOff(chip, voiceOf(ti));
        }
    }

    // --------------------------------------------------------- DOTRACK

    fn doTrack(self: *SwPlayer, ti: u8, e: anytype) void {
        const t = &self.tracks[ti];
        const chip = &self.chips[chipOf(ti)];
        const vi = voiceOf(ti); // the SID register block, 0..2
        const v = &chip.voices[vi];
        const sink_v = self.sinkFor(e, chipOf(ti));
        const sink = &sink_v;
        if (self.released) {
            if (t.cur_ins != 0) v.tickFull(chip, sink, vi);
            return;
        }
        if (t.halted) {
            // END OF TUNE: tick 1 found the $FE and took SPDCNT back to 1
            // (`dec SPDCNT,x`), so it finds it again on every call and the
            // last state keeps sounding. Unless another track sets a tempo
            // of 0 or 1: then this one never sees tick 1 either, and falls
            // through to tick 0 over and over.
            t.spd_cnt = 1;
            if (t.read) self.tempoStep(t);
            if (t.spd_cnt != 0) {
                if (t.cur_ins != 0) v.tickFull(chip, sink, vi);
                self.leaveZp(t, 1, .full);
                return;
            }
        } else self.tempoStep(t);
        const tick = t.spd_cnt;
        t.spd_cnt +%= 1;

        const action: ChainAction = switch (tick) {
            0 => self.tick0(t, v, sink, ti),
            // `cmp #2 / bpl` is signed: $82-$FF are "below 2" as well. Only
            // a funktempo of 0 lets a row run that long (`$11 05`): then
            // tick 1 steps a byte on every call until SPDCNT wraps to 0
            1, 0x82...0xFF => self.tick1(t, v, sink, ti),
            2 => self.tick2(t, v, sink, ti),
            else => .full,
        };
        switch (action) {
            // CNTPLAY guard (2058-2061): no chain until an instrument was
            // ever selected on this track (CURINS still 0 from INITER).
            .full => if (t.cur_ins != 0) v.tickFull(chip, sink, vi),
            // .tables_only is the HRENDER entry (1593-1621) and it does
            // NOT pass through that guard: HARDRST falls into `ldy CURINS,x
            // / lda INSPTLO,y / jmp WFARPTB` with no test for zero, so the
            // two HR ticks before a track's FIRST note run the WF-arp chain
            // over instrument 0 = instrument 1 (see instrument()). Proven
            // on the shipped egblues export: its track 1 writes
            // $C2/$62/ctrl $1A two calls before its first note = FREQTBL[HR-
            // AD $4F] + DETUNER HR-SR $51, and ELPIANO1's control byte.
            .tables_only => v.tickTablesOnly(chip, sink, vi, self.instrument(t.cur_ins)),
            .none => {},
        }
        self.leaveZp(t, tick, action);
    }

    /// The tempo compare (1341-1384), `sec / sbc tempo / beq / bvc`: equal
    /// -> the next row, on in the program; a SIGNED OVERFLOW -> the next
    /// row, back to TMPBASE. For a bit7 entry that is SPDCNT >= tempo&$7F.
    /// It has a second case: a tempo set BELOW the tick the row has already
    /// reached never matches, and SPDCNT runs up until $80 minus anything
    /// overflows — a row of 128 calls, not of the 256 a wrap would take.
    fn tempoStep(self: *const SwPlayer, t: *Track) void {
        const tp = self.tempoAt(t.tmp_pos);
        const r = t.spd_cnt -% tp;
        if (r == 0) {
            t.spd_cnt = 0;
            t.tmp_pos +%= 1;
        } else if ((t.spd_cnt ^ tp) & (t.spd_cnt ^ r) & 0x80 != 0) {
            t.spd_cnt = 0;
            t.tmp_pos = t.tmp_base;
        }
    }

    /// What PLAYERZP holds when a track is done, for the next voice's sake.
    fn leaveZp(self: *SwPlayer, t: *const Track, tick: u8, action: ChainAction) void {
        // a staccato hard restart returns with the UPCOMING instrument
        // loaded: hardRestartPhase put it there
        if (tick < 2 and action == .none) return;
        // CNTPLAY and STRTINS load CURINS's instrument if there is one,
        // HRENDER loads it unasked (0 = instrument 1, see instrument())
        if (t.cur_ins != 0 or action == .tables_only) {
            if (self.instrument(t.cur_ins)) |i| self.zp = i;
        } else if (tick < 2) {
            // ticks 0 and 1 loaded the PATTERN's address and nothing
            // replaced it. Pattern bytes are not modelled: only a track
            // running at another tempo from its first row could read them
            self.zp = &swinst.DEAD_RAM;
        } // later ticks touch nothing: the voice before's stands
    }

    /// TICK_0 (1388-1524): fetch the row, apply delayed seq-FX, HR mask 2.
    fn tick0(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8) ChainAction {
        const chip = &self.chips[chipOf(ti)];
        t.fetch_row = t.row; // latch the AUDIBLE position (see Track)
        t.fetch_ptn = t.cur_ptn;
        t.fetch_seq = t.seq_pos;
        t.cur_ifx = 0;
        t.cur_fx2 = 0;
        chip.main_vol = self.seq_volu[chipOf(ti)]; // delayed volume orderlist-FX
        if (t.seq_tempo != 0) { // delayed track-tempo orderlist-FX
            self.setTrackTempo(t, ti, t.seq_tempo | 0x80);
            t.seq_tempo = 0;
        }

        const r = t.readRow(self.pattern(t.cur_ptn).rows_data);
        t.cur_not = r.note;
        t.cur_ifx = r.ins;
        t.cur_fx2 = r.fx;
        // CURVAL loads only under a big-FX byte (the 6502 read a
        // value byte only then); a stale CURVAL is unobservable —
        // bigFx always runs on the tick that assigned it fresh
        if (r.fx != 0 and r.fx & 0xE0 == 0) t.cur_val = r.val;
        return self.hardRestartPhase(t, v, sink, ti, 2);
    }

    /// TICK_1 (1628-1728): delayed transpose, pattern-end lookahead /
    /// orderlist walk, HR mask 1.
    fn tick1(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8) ChainAction {
        t.transp = t.transp2;
        const rows = self.pattern(t.cur_ptn).rows_data;
        // PACKCNT counting: PTNPOS stays in place. The grid's own packed
        // rests count by row, so a SECOND tick 1 in one of them (tick $82
        // and up) finds the first one's step not yet taken by a tick 0
        const counting = t.pack_cnt != 0 or (!t.read and !t.mid and
            t.ptn_pos < rows.len and swmod.rowIsRest(rows[t.ptn_pos]) and
            swmod.restSpan(rows, t.ptn_pos)[0] != t.ptn_pos);
        if (!counting) {
            var next = t.*;
            if (t.mid or !t.read) { // off the grid, or stepping again
                next.stepByte(rows);
                next.row = next.ptn_pos;
                next.mid = next.ptn_k != 0;
                next.read = false;
            } else next.seekRow(t.ptn_pos +| 1);
            // the byte-walk's $FF lookahead (a row's own $FF too, when the
            // walk came to stand inside one)
            if (next.byteAt(rows) == 0xFF) {
                self.advanceSequence(t);
                if (t.halted) return .full;
            } else t.* = next;
        }
        return self.hardRestartPhase(t, v, sink, ti, 1);
    }

    /// HARDRST (1517-1592): decide whether a real note is pending and
    /// perform the HR phase for this tick's ctrl-bit mask.
    fn hardRestartPhase(
        self: *SwPlayer,
        t: *Track,
        v: *swv.SwVoice,
        sink: anytype,
        ti: u8,
        mask: u8,
    ) ChainAction {
        const vi = voiceOf(ti);
        if (t.cur_not == 0 or t.cur_not >= 0x60) return .full; // no new note
        if (t.cur_fx2 == 0x03) return .full; // portamento row
        if (v.slidevib == 0xFF) return .full; // pending note-FX portamento
        if (t.cur_ifx == 0x3F) return .full; // legato
        // HARDRST leaves the C flag from its dispatch compares (cpy #$03
        // on CURFX2, then cpy #$3F when the ins column is nonzero), and
        // nothing on the HR/HRENDER->WFARPTB path touches it — so a WF
        // hold tick feeds it into WRPITCH's un-normalized adc DETUNER
        // (+1 freq LSB when the pending row carries an ins small-FX).
        // Verified against cRSID with a C-flag probe at the shipped
        // player's $164F (flashitback voice 3, tick-1 holds).
        v.wr_carry = if (t.cur_ifx != 0) t.cur_ifx >= 0x3F else t.cur_fx2 >= 0x03;
        const insnum = if (t.cur_ifx != 0 and t.cur_ifx < 0x3F) t.cur_ifx else t.cur_ins;
        const upcoming = self.instrument(insnum) orelse return .tables_only;
        if (upcoming.byte(swinst.OFF_CTRL) & mask != 0) {
            if (v.hardRestartWith(upcoming, sink, vi)) { // staccato
                self.zp = upcoming;
                return .none;
            }
        }
        // note pending: vibrato/filter/pulse are skipped these frames
        return .tables_only;
    }

    /// Orderlist walk at a pattern boundary (SEQFXLP 1663-1700).
    fn advanceSequence(self: *SwPlayer, t: *Track) void {
        if (self.pattern_mode) {
            // F6: the pattern IS the loop — each track wraps at its own
            // length (polymetric), and the orderlist is not consulted
            t.seekRow(0);
            return;
        }
        var seq = self.module.sequences[t.seq_idx];
        var y: usize = @as(usize, t.seq_pos) + 1;
        var guard: u16 = 0;
        while (guard < 512) : (guard += 1) {
            const val = if (y < seq.len) seq[y] else 0xFE;
            if (val < 0x80) { // pattern number
                t.cur_ptn = if (val == 0) 1 else val;
                t.seq_pos = @intCast(@min(y, 255));
                t.seekRow(0);
                return;
            }
            if (val == 0xFE) { // end of tune: freeze this track
                t.halted = true;
                return;
            }
            if (val == 0xFF) { // loop / jump (target follows)
                y += 1;
                const target = if (y < seq.len) seq[y] else 0;
                if (target & 0x80 != 0) { // subtune jump (this track only)
                    const st = target & 0x7F;
                    if (st < self.module.subtuneCount()) {
                        t.seq_idx = @as(usize, st) * self.n_tracks +
                            (t.seq_idx % self.n_tracks);
                        seq = self.module.sequences[t.seq_idx];
                    }
                    y = 0;
                } else {
                    y = target;
                }
                continue; // re-dispatch at the jump target
            }
            // seq-FX $80..$FD
            self.seqFx(t, val);
            y += 1;
            // illegal FX-then-$FF: skip looping, replay current pattern
            if (y < seq.len and seq[y] == 0xFF) {
                t.seekRow(0);
                return;
            }
        }
        t.halted = true; // runaway orderlist
    }

    /// SEQ_FX (3007-3049).
    fn seqFx(self: *SwPlayer, t: *Track, val: u8) void {
        if (val <= 0x9F) { // transpose $80..$9F, $90 = original
            t.transp2 = val -% 0x90;
        } else if (val <= 0xAF) { // main volume (delayed)
            self.seq_volu[chipOf(t.seq_idx % self.n_tracks)] = val & 0x0F;
        } else if (val <= 0xEF) { // track tempo (delayed)
            t.seq_tempo = val - 0xB0;
        } // $F0..$FD: visual NOPs
    }

    /// TICK_2 (1736-2054): instrument select, note dispatch, row FX.
    fn tick2(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8) ChainAction {
        const chip = &self.chips[chipOf(ti)];
        const vi = voiceOf(ti);
        // the fetched row becomes AUDIBLE now — promote the UI latch
        // (before any early return; porta rows are this row too) —
        // and the ring's `row` for this track with it (XXI.d)
        t.ui_row = t.fetch_row;
        t.ui_ptn = t.fetch_ptn;
        t.ui_seq = t.fetch_seq;
        self.event(.{ .kind = .row, .track = ti, .ptn = t.ui_ptn, .row = t.ui_row, .seq = t.ui_seq });
        var ins_selected = false;
        if (t.cur_ifx != 0 and t.cur_ifx < MAXINSTAMOUNT) {
            t.cur_ins = t.cur_ifx;
            ins_selected = true;
        }
        // `ldy CURINS,x / bne STRTINS / jmp LEGATOO` (1753-1755): with no
        // instrument EVER selected, tick 2 skips the whole note dispatch
        // and lands on LEGATOO — INSPTFX, then the waveform register
        // alone. NOTE_FX never runs, which is why a $7E gate-off on a
        // virgin voice does NOT set PTNGATE (ramos opens with one, and
        // treating it as a real gate-off un-muted the WF table for the
        // rest of the tune). The test is on CURINS itself, not on whether
        // the lookup resolved — instrument 0 resolves fine (see
        // instrument()), it is just not "selected".
        if (t.cur_ins == 0) {
            // ... and INSPTFX runs without an instrument pointer of its own:
            // the FX that take a byte from the instrument (`$2x`/`$3x`/`$5x`/
            // `$6x`, the vibrato's, `$0A`/`$0B`) take it through PLAYERZP as
            // the voice before left it. FuuKak opens with `$7E $60` on
            // track 2 and gets instrument 1's sustain off track 3 (s180).
            const none = v.inst;
            v.inst = self.zp;
            self.insPtFx(t, v, sink, ti);
            v.inst = none;
            v.writeWaveOnly(sink, vi);
            return .none;
        }
        const inst_ = self.instrument(t.cur_ins) orelse {
            self.insPtFx(t, v, sink, ti);
            v.writeWaveOnly(sink, vi);
            return .none;
        };
        v.inst = inst_; // CURINS drives the chain from now on

        if (t.cur_not == 0) { // empty note column
            self.insPtFx(t, v, sink, ti);
            return .full;
        }
        if (t.cur_not >= 0x60) { // note-column FX
            self.event(.{ .kind = .note_off, .track = ti, .ptn = t.ui_ptn, .row = t.ui_row, .seq = t.ui_seq, .a = t.cur_not });
            self.noteFx(t, v, sink, ti);
            self.insPtFx(t, v, sink, ti);
            return .full;
        }

        // real note: DPITCH set first (also the portamento target)
        v.dpitch = t.cur_not +% inst_.byte(swinst.OFF_OCTAVE) +% t.transp;
        // THE UI'S NOTE FLASH counts NOTES, not gates (s117, m64: a
        // column tied with L= or slid into by a porta showed no flash
        // where a note plainly stood). Every road below plays this
        // row's note — the porta row, the pending glide, the $3F
        // legato and the plain start — so the tick lands here, before
        // they part. The chip never sees this byte.
        const nt = &self.note_trig[ti];
        nt.store(nt.load(.monotonic) +% 1, .monotonic);
        self.event(.{ .kind = .note_on, .track = ti, .ptn = t.ui_ptn, .row = t.ui_row, .seq = t.ui_seq, .a = t.cur_not, .b = t.cur_ins });

        if (t.cur_fx2 == 0x03) { // tone portamento row: no sound init
            self.insPtFx(t, v, sink, ti); // (BIGFX03 sets slidevib/speed)
            v.writeWaveOnly(sink, vi);
            return .none;
        }
        if (v.slidevib == 0xFF) { // note-FX portamento pending: glide
            v.slidevib = 0x83; // keep the precomputed default speed
            self.insPtFx(t, v, sink, ti);
            v.writeWaveOnly(sink, vi);
            return .none;
        }
        if (t.cur_ifx == 0x3F) { // legato: max-speed slide, no retrigger
            v.freqmod_hi = 0x7F;
            v.slidevib = 0x83;
            self.insPtFx(t, v, sink, ti);
            v.writeWaveOnly(sink, vi);
            return .none;
        }

        v.noteStart(chip, sink, vi, t.cur_not, t.transp, inst_, ins_selected);
        self.insPtFx(t, v, sink, ti);
        v.writeWaveOnly(sink, vi);
        return .none; // no tables on the note-start frame
    }

    // ------------------------------------------------------------ row FX

    /// NOTE_FX (3069-3175): note-column values $60..$7E.
    fn noteFx(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8) void {
        const chip = &self.chips[chipOf(ti)];
        const vi = voiceOf(ti);
        _ = sink;
        const n = t.cur_not;
        if (n < 0x78) { // $60-$6F (and unused $70-$77): vibrato amplitude
            self.vibAmpFx(v, n & 0x0F);
            return;
        }
        switch (n) {
            // portamento note-FX: default speed 110. $7F is it again: NOTEFXTBL
            // ends on a 0, the branch offset of the first routine
            0x78, 0x7F => {
                v.slidevib = 0xFF;
                v.setFmod(110);
            },
            0x79 => v.wf_ghost |= 0x02, // sync on
            0x7A => v.wf_ghost &= ~@as(u8, 0x02),
            0x7B => v.wf_ghost |= 0x04, // ring on
            0x7C => v.wf_ghost &= ~@as(u8, 0x04),
            0x7D => v.gateOn(),
            0x7E => v.gateOff(chip, vi),
            else => {},
        }
    }

    /// VIBAMFX: amplitude from the FX, rate from the instrument, type
    /// restored from ctrl (FORCVIB), phase re-seeded; delay NOT reloaded.
    fn vibAmpFx(self: *SwPlayer, v: *swv.SwVoice, amp: u8) void {
        _ = self;
        const inst_ = v.inst orelse return;
        v.slidevib = inst_.byte(swinst.OFF_CTRL) & 0x30; // FORCVIB
        const rate = inst_.byte(swinst.OFF_VIB) & 0x0F;
        v.setVibr((amp << 4) | rate);
    }

    /// INSPTFX (3179-3211): instrument-column small-FX then FX column.
    fn insPtFx(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8) void {
        if (t.cur_ifx >= 0x40) {
            self.event(.{ .kind = .effect, .track = ti, .ptn = t.ui_ptn, .row = t.ui_row, .seq = t.ui_seq, .a = t.cur_ifx });
            self.smallFx(t, v, sink, ti, t.cur_ifx);
        }
        if (t.cur_fx2 == 0) return;
        self.event(.{ .kind = .effect, .track = ti, .ptn = t.ui_ptn, .row = t.ui_row, .seq = t.ui_seq, .a = t.cur_fx2, .b = t.cur_val });

        if (t.cur_fx2 >= 0x20) {
            self.smallFx(t, v, sink, ti, t.cur_fx2);
        } else {
            self.bigFx(t, v, sink, ti, t.cur_fx2, t.cur_val);
        }
    }

    /// SMALPFX (3249-3426).
    fn smallFx(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8, fx: u8) void {
        const chip = &self.chips[chipOf(ti)];
        _ = t;
        const x: u8 = fx & 0x0F;
        switch (fx >> 4) {
            0x2, 0x3, 0x5, 0x6 => v.envNibble(sink, voiceOf(ti), fx), // attack, decay, sustain, release
            0x4 => v.wf_ghost = (x << 4) | (v.wf_ghost & 0x0F), // waveform
            0x7 => { // chord select
                v.cur_chord = x;
                v.chord_pos = chip.chordBase(x);
            },
            0x8 => self.vibAmpFx(v, x), // vibrato amplitude
            0x9 => v.vib_frequ = x *% 2, // vibrato rate only
            0xA => { // main volume (+ shadow so tick-0 restore keeps it)
                chip.main_vol = x;
                self.seq_volu[chipOf(ti)] = x;
            },
            0xB => chip.flt_band = x << 4, // filter band
            0xC => { // chord/arp speed + instant step
                v.arp_sped = x;
                v.arp_scnt = 0xFF;
            },
            0xD => v.detuner = x *% 8, // detune
            // $Ex ctrl-nibble: DEAD CODE in the real player — SMALFXE
            // computes (WFGHOST & $F0) | x into A and rts's without
            // storing ("rts ;jmp WRITEWF", 3405-3412). Verified: futuco
            // p$24 uses $E0 and the .sid export's ghost is unchanged.
            0xE => {},
            // resonance: `sta RESONIB+1`, the FIRST chip's, whatever chip the
            // track plays (the band one case up does ask, SIDBND2)
            0xF => self.chips[0].reso_nib = x << 4,
            else => {},
        }
    }

    /// Big-FX dispatch (3483-3801). $1D/$1E are EXTRA-player-only
    /// (DELAYSUPPORT) and ignored here; $17-$1B alias $1C.
    fn bigFx(self: *SwPlayer, t: *Track, v: *swv.SwVoice, sink: anytype, ti: u8, fx: u8, val: u8) void {
        const chip = &self.chips[chipOf(ti)];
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
            0x05 => v.writeAd(sink, voiceOf(ti), val), // AD raw
            0x06 => v.writeSr(sink, voiceOf(ti), val), // SR raw
            0x07 => { // chord select (full byte)
                v.cur_chord = val;
                v.chord_pos = chip.chordBase(val);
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
                // `sta flprog1.FLTPOSI+1`: always the FIRST chip's program
                // ("other SIDs? (2SID/3SID)", Hermit's own note there)
                self.chips[0].flt_posi = swv.tableRow(val, i.byte(swinst.OFF_FLT_PTR));
                self.chips[0].cwep_cnt = 0;
            },
            0x0C => { // chord/arp speed
                v.arp_sped = val;
                v.arp_scnt = 0xFF;
            },
            0x0D => v.detuner = val,
            0x0E => v.pw_hi = val & 0x0F, // PW bits 8-11 (low 8 keep)
            0x0F => chip.ctf_hi = val, // cutoff high byte
            0x10 => { // main single tempo (all tracks)
                self.tempo_tbl[0] = val | 0x80;
                self.allTracksTempoBase(0);
            },
            0x11 => { // main funktempo (nibble pair)
                self.tempo_tbl[0] = val >> 4;
                self.tempo_tbl[1] = (val & 0x0F) | 0x80;
                self.allTracksTempoBase(0);
            },
            0x12 => if (val != 0) self.allTracksTempoBase(self.progBase(val)), // main program; 0: `beq RTBIGFX`
            0x13 => self.setTrackTempo(t, ti, val | 0x80), // track tempo
            0x14 => { // track funktempo
                const slot = trkSlot(ti);
                self.tempo_tbl[slot] = val >> 4;
                self.tempo_tbl[slot + 1] = (val & 0x0F) | 0x80;
                t.tmp_base = slot;
                t.tmp_pos = slot;
            },
            0x15 => if (val != 0) { // track tempo program; there is no 0
                t.tmp_base = self.progBase(val);
                t.tmp_pos = t.tmp_base;
            },
            0x16 => v.slidevib = val & 0x30, // vibrato type
            0x17...0x1C => chip.flshift = val, // $17-$1B alias $1C
            0x1D, 0x1E => {}, // track/note delay: EXTRA player only
            // raw $D417. From chips 3 and 4 SID-Wizard's own returns with its
            // `pha` still on the stack and derails; ours does what it means
            0x1F => {
                chip.fswitch = val & 0x0F;
                chip.reso_nib = val & 0xF0;
            },
            else => {},
        }
    }

    fn setTrackTempo(self: *SwPlayer, t: *Track, ti: u8, tempo_val: u8) void {
        const slot = trkSlot(ti);
        self.tempo_tbl[slot] = tempo_val;
        t.tmp_base = slot;
        t.tmp_pos = slot;
    }

    fn allTracksTempoBase(self: *SwPlayer, base: u8) void {
        for (&self.tracks) |*t| {
            t.tmp_base = base;
            t.tmp_pos = base;
        }
    }

    /// TEMPTRLO[vv]: tempo program vv (1-based) -> assembled-table index.
    fn progBase(self: *const SwPlayer, val: u8) u8 {
        const idx: usize = val - 1; // the FX keep 0 out
        if (idx >= self.module.tempo_prog_bases.len) return self.tempoProgs();
        return self.tempoProgs() +% self.module.tempo_prog_bases[idx];
    }
};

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

/// Kill waveform+gate on every voice of every chip the module names —
/// a .sws is two chips, a .swq four, and a reset that silenced only the
/// first left the rest of the rig sustaining (session 19). Public
/// because main.zig's co-play transport drains its own reset and had
/// its own one-chip copy of this loop.
pub fn silence(self: *const SwPlayer, e: anytype) void {
    for (0..self.n_chips) |c| {
        var voice: u8 = 0;
        while (voice < 3) : (voice += 1) e.write(c, voice * 7 + 4, 0);
    }
}

// ---------------------------------------------------------------- tests

const FakeEngine = struct {
    regs: [32]u8 = @splat(0),
    writes: u32 = 0,
    pub fn write(self: *FakeEngine, sid_idx: usize, addr: u8, value: u8) void {
        _ = sid_idx;
        if (addr < 32) self.regs[addr] = value;
        self.writes += 1;
    }
};

// A stop/rewind that silences ONE chip is not a stop: a held gate keeps
// its oscillator sounding forever, and on a .sws the other three voices
// were exactly that (m64, session 19 — an instrument whose WF table
// never gates off, still playing on SID 2 after F8).
test "reset silences EVERY chip of a multi-SID module" {
    const ChipEngine = struct {
        ctrl: [4][3]u8 = @splat(@splat(0xFF)), // [chip][voice] control reg
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            if (addr % 7 == 4 and addr < 21 and sid_idx < 4)
                self.ctrl[sid_idx][addr / 7] = value;
        }
    };
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/childhood.sws", 1 << 20);
    defer gpa.free(bytes);
    const mod = try swmod.load(gpa, bytes); // 2SID: six voices to kill
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 2), mod.chips());

    var p = SwPlayer.init(mod, 0);
    var ce = ChipEngine{};
    p.reset_request.store(true, .release);
    p.playerCall(&ce); // stopped: the reset drain runs, nothing else
    for (0..mod.chips()) |c| {
        for (ce.ctrl[c]) |v| try std.testing.expectEqual(@as(u8, 0), v);
    }
    // ... and no writes leak onto chips the module does not have
    for (mod.chips()..4) |c| {
        for (ce.ctrl[c]) |v| try std.testing.expectEqual(@as(u8, 0xFF), v);
    }
}

// THE SELECTOR IS WHERE PLAYBACK STARTS (s77, m64: *"F5 always
// considers the CURRENT subtune"*). The UI writes `subtune` and then
// release-stores `reset_request`; the drain acq_rel-swaps the flag and
// reads the field, so the pick is published by the start that follows —
// the `pattern_req` idiom, one field wide. This pins that a reset lands
// track 0 on the picked subtune's orderlist, and that a SUBTUNE JUMP
// moves `subtune_pub` (what the order face follows) without touching
// the start subtune, which is what makes F5 repeatable.
test "s77: a reset starts on the SELECTED subtune; a jump moves only the pub" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());
    // subtune 1 ends in a jump to subtune 2 (`$FF $81`), subtune 2 in
    // its own END — the shape `subjumper.swm` plays
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0xFF, 0x81 }));

    var p = SwPlayer.init(mod, 0);
    var fe = FakeEngine{};
    try std.testing.expectEqual(@as(usize, 0), p.tracks[0].seq_idx);

    // the UI's pick, then a start: the drain lands on subtune 2
    p.subtune = 1;
    p.reset_request.store(true, .release);
    p.playerCall(&fe); // stopped: the reset drain runs, nothing else
    try std.testing.expectEqual(@as(u8, 1), p.subtune);
    try std.testing.expectEqual(mod.tracks(), p.tracks[0].seq_idx);

    // ... and back, which is the same road (nothing is one-way)
    p.subtune = 0;
    p.reset_request.store(true, .release);
    p.playerCall(&fe);
    try std.testing.expectEqual(@as(usize, 0), p.tracks[0].seq_idx);

    // NOW THE JUMP: run subtune 1 until track 0 follows its `U02`. The
    // START subtune stays 0, so F5 is repeatable — only the pub moves,
    // and the order face follows THAT.
    p.playing.store(true, .release);
    var i: u32 = 0;
    while (i < 4000 and p.subtune_pub.load(.acquire) == 0) : (i += 1) p.playerCall(&fe);
    try std.testing.expectEqual(@as(u8, 1), p.subtune_pub.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), p.subtune);
    try std.testing.expectEqual(mod.tracks(), p.tracks[0].seq_idx);
}

// A `$FF $8x` moves ONE track (SID-Wizard's `SETSEQA`: *"SET SEQUENCE
// ON ONE TRACK (USED BY SUBTUNE-JUMP FX)"*), so the tracks can be in
// different subtunes at once — and the order face, which holds one
// subtune's orderlists, must be able to ASK before it draws one. No SW
// 1.97 example does it (10 of 102 modules have subtunes; all 10 jump
// every track together), so the witness has to be built here.
test "s78: a subtune jump is PER TRACK, and every track publishes its own" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    try std.testing.expectEqual(@as(?usize, 1), mod.addSubtune());
    // track 0 jumps to subtune 2 after one phrase; tracks 1 and 2 loop
    // where they are — the split no shipped tune has ever had
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0xFF, 0x81 }));
    try std.testing.expect(mod.setSeq(1, &[_]u8{ 0x02, 0xFF, 0x00 }));
    try std.testing.expect(mod.setSeq(2, &[_]u8{ 0x03, 0xFF, 0x00 }));

    var p = SwPlayer.init(mod, 0);
    var fe = FakeEngine{};
    p.playing.store(true, .release);
    var i: u32 = 0;
    while (i < 4000 and p.subtune_pub.load(.acquire) == 0) : (i += 1) p.playerCall(&fe);
    // track 0 moved; the other two did not, and each says so for itself
    try std.testing.expectEqual(@as(u5, 1), p.trackPub(0).sub);
    try std.testing.expectEqual(@as(u5, 0), p.trackPub(1).sub);
    try std.testing.expectEqual(@as(u5, 0), p.trackPub(2).sub);
    // ... which is exactly the question the order face asks: do they
    // agree? (main.zig stops following and says SUBTUNES SPLIT.)
    const agree = p.trackPub(1).sub == p.trackPub(0).sub and
        p.trackPub(2).sub == p.trackPub(0).sub;
    try std.testing.expect(!agree);
}

test "demo-example plays: notes trigger, registers move" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20);
    defer gpa.free(bytes);
    const mod = try swmod.load(gpa, bytes);
    defer mod.deinit();

    var p = SwPlayer.init(mod, 0);
    p.playing.store(true, .release);
    var fe = FakeEngine{};

    // run 4 seconds of player calls (2x multispeed tune -> 100 calls/s)
    var gates: u32 = 0;
    var freq_changes: u32 = 0;
    var last_freq: u8 = 0;
    var i: u32 = 0;
    while (i < 400) : (i += 1) {
        p.playerCall(&fe);
        if (fe.regs[4] & 1 != 0) gates += 1;
        if (fe.regs[0] != last_freq) {
            freq_changes += 1;
            last_freq = fe.regs[0];
        }
    }
    try std.testing.expect(!p.ended());
    try std.testing.expect(gates > 50); // notes are playing with gates on
    try std.testing.expect(freq_changes > 10); // pitches move
    try std.testing.expect(fe.regs[0x18] & 0x0F != 0); // volume audible
}

// s117 (m64: "no note flashes on notes ... in SID/SWM columns with
// instrument effect L="). The UI's note counter counts NOTES, not gate
// starts. congabeat's first pattern ties every track at row $0A with
// L= ($3F, no retrigger) — walking the tune row by row, the counter
// must tick on THAT row exactly as on a plain note row, and must NOT
// tick on row $08 (=== gate-offs) or an empty row.
test "note_trig counts notes, not gates: congabeat's L= row ticks it" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const mod = try swmod.load(gpa, bytes);
    defer mod.deinit();

    var p = SwPlayer.init(mod, 0);
    p.playing.store(true, .release);
    var fe = FakeEngine{};
    // per row of the first pattern on track 0: did the counter move?
    var ticked: [12]bool = @splat(false);
    var last = p.note_trig[0].load(.monotonic);
    var last_row: u8 = 0xFF;
    var calls: u32 = 0;
    while (calls < 200 and p.tracks[0].ui_row < 12) : (calls += 1) {
        p.playerCall(&fe);
        const row = p.tracks[0].ui_row;
        const now = p.note_trig[0].load(.monotonic);
        if (now != last) {
            // the call that carries the transport onto row 12 can tick
            // there too — a row this table does not cover (s128b: the
            // write past the array was a silent stack clobber in
            // ReleaseFast and an index panic in Debug)
            if (row < ticked.len) ticked[row] = true;
            last = now;
        }
        last_row = row;
    }
    try std.testing.expect(ticked[0x00]); // D-5 01: a plain start
    try std.testing.expect(!ticked[0x01]); // an empty row
    try std.testing.expect(ticked[0x04]); // D#5 with no instrument column
    try std.testing.expect(ticked[0x07]); // E-5 02
    try std.testing.expect(!ticked[0x08]); // ===: a gate-off is not a note
    try std.testing.expect(ticked[0x09]); // E-5
    try std.testing.expect(ticked[0x0A]); // D-5 L=: THE TIE — a note, no retrigger
    try std.testing.expect(ticked[0x0B]); // B-4 58
}

// F6's PATTERN TRANSPORT: the requested combination loops — each track
// wraps at its OWN pattern's length, the orderlists are never walked,
// and a full reset returns to the song.
test "pattern mode: the combination loops polymetrically, reset leaves it" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const mod = try swmod.load(gpa, bytes);
    defer mod.deinit();

    var p = SwPlayer.init(mod, 0);
    var fe = FakeEngine{};
    // ask for patterns 1 / 5 / 3 on tracks 1 / 2 / 3
    p.pattern_req[0] = 1;
    p.pattern_req[1] = 5;
    p.pattern_req[2] = 3;
    p.pattern_request.store(true, .release);
    p.playing.store(true, .release);

    const len = [3]usize{
        mod.patterns[0].rows_data.len,
        mod.patterns[4].rows_data.len,
        mod.patterns[2].rows_data.len,
    };
    var wrapped = [3]bool{ false, false, false };
    var i: u32 = 0;
    while (i < 3000) : (i += 1) {
        p.playerCall(&fe);
        for (0..3) |t| {
            const tr = &p.tracks[t];
            // the track NEVER leaves its requested pattern ...
            try std.testing.expectEqual(
                @as(u8, p.pattern_req[t]),
                tr.cur_ptn,
            );
            // ... and its row stays inside that pattern's own length
            try std.testing.expect(tr.ptn_pos < len[t]);
            if (tr.row == 0 and i > 500) wrapped[t] = true;
        }
    }
    try std.testing.expect(p.pattern_mode);
    try std.testing.expect(!p.ended());
    for (wrapped) |w| try std.testing.expect(w); // every track looped
    try std.testing.expect(fe.regs[0x18] & 0x0F != 0); // and it SOUNDS

    // F5/F8: the full reset drains the mode and the song comes back
    p.reset_request.store(true, .release);
    p.playerCall(&fe);
    try std.testing.expect(!p.pattern_mode);
}

test "a pattern loop from a row: every track where it stands after that many rows, a funktempo too" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    mod.subtune_tempos[0] = .{ 4, 7 | 0x80 }; // odd rows are longer
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const tune = try swmod.load(gpa, bytes);
    defer tune.deinit();
    for ([_]*swmod.SwModule{ mod, tune }) |m| for ([_]u8{ 0, 1, 5, 14, 31, 40, 200 }) |from| {
        // one from the top, one from the row: the same rows with the same lengths from there on
        var top = SwPlayer.init(m, 0);
        var here = SwPlayer.init(m, 0);
        here.pattern_row = from;
        var fe = [2]FakeEngine{ .{}, .{} };
        for ([_]*SwPlayer{ &top, &here }, &fe) |p, *e| {
            for (0..p.n_tracks) |t| p.pattern_req[t] = @intCast(@min(t + 1, m.patterns.len));
            p.pattern_request.store(true, .release);
            p.playing.store(true, .release);
            p.playerCall(e);
        }
        for (0..here.n_tracks) |t| {
            const len = m.patterns[here.tracks[t].cur_ptn - 1].rows_data.len;
            try std.testing.expectEqual(from % len, here.tracks[t].ui_row);
        }
        const n = @max(m.header.fspeed, 1);
        // what each track plays: a line for each row, how long the one before it was
        var seen: [2][3][64][2]u32 = undefined;
        for ([_]*SwPlayer{ &top, &here }, &fe, &seen, [_]usize{ from, 0 }) |p, *e, *out, skip| {
            for (0..3) |t| {
                var rows: usize = 0;
                var last: u32 = 0;
                var was = p.tracks[t].row;
                p.pattern_request.store(true, .release);
                p.playerCall(e);
                was = p.tracks[t].row;
                last = 0;
                var call: u32 = 0;
                while (rows < skip + 40 and call < 60000) : (call += 1) {
                    p.playerCall(e);
                    if (p.tracks[t].row == was) continue;
                    if (rows >= skip) out[t][rows - skip] = .{ p.tracks[t].row, (call - last) / n };
                    rows += 1;
                    was = p.tracks[t].row;
                    last = call;
                }
            }
        }
        // (the first length counts from the start)
        for (0..3) |t| {
            for (seen[0][t][0..40], seen[1][t][0..40], 0..) |a, b, i| {
                try std.testing.expectEqual(a[0], b[0]);
                if (i > 0) try std.testing.expectEqual(a[1], b[1]);
            }
        }
    };
}

// F7 ON THE SWM SONG FACE (s179, m64: *"place the cursor on a row and
// start from there"*): every track starts at ONE orderlist position —
// SID-Wizard's Shift+SPACE then F2. The orderlist FX before it still
// count; a position landing ON an FX applies it and plays the phrase
// after; a track whose list ends first follows its own end (a jump
// loops, an END halts); position 0 is the plain start.
test "s179: startAt puts every track on one orderlist position" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    // track 1: 01, TRANSPOSE +2, 02, 03, then a jump back to 00
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0x92, 0x02, 0x03, 0xFF, 0x00 }));
    // track 2: four phrases and a loop — a TRACK TEMPO before row 2
    try std.testing.expect(mod.setSeq(1, &[_]u8{ 0x04, 0xB3, 0x05, 0x06, 0xFF, 0x00 }));
    // track 3: one phrase and an END
    try std.testing.expect(mod.setSeq(2, &[_]u8{ 0x07, 0xFE }));

    var p = SwPlayer.init(mod, 0);

    // ROW 2: track 1 on phrase 02 with the transpose before it applied,
    // track 2 on 05 with its tempo pending, track 3 past its END: silent
    p.startAt(2);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].seq_pos);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].cur_ptn);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].transp);
    try std.testing.expectEqual(@as(u8, 0), p.tracks[0].ptn_pos);
    try std.testing.expectEqual(@as(u8, 5), p.tracks[1].cur_ptn);
    try std.testing.expectEqual(@as(u8, 3), p.tracks[1].seq_tempo);
    try std.testing.expect(!p.tracks[0].halted);
    try std.testing.expect(p.tracks[2].halted);
    // ... and the playhead the UI reads says the same before a sound
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].ui_seq);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].ui_ptn);

    // ROW 1 stands on the TRANSPOSE: it applies, the phrase after plays
    p.startAt(1);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].seq_pos);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].transp);
    try std.testing.expect(p.tracks[2].halted); // row 1 IS its END

    // PAST track 1's end its jump loops it to the top — with the
    // transpose it passed on the way, as the song would have it there
    p.startAt(9);
    try std.testing.expectEqual(@as(u8, 0), p.tracks[0].seq_pos);
    try std.testing.expectEqual(@as(u8, 1), p.tracks[0].cur_ptn);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].transp);

    // ROW 0 is F5's start, field for field where it counts
    p.startAt(0);
    for (0..3) |t| try std.testing.expectEqual(@as(u8, 0), p.tracks[t].seq_pos);
    try std.testing.expectEqual(@as(u8, 0), p.tracks[0].transp);
    try std.testing.expect(!p.tracks[2].halted);
}

// ... and through the request the UI raises: the drain lands the
// position, the transport plays from it, and the published playhead
// stays on that row's phrases until they end.
test "s179: seq_request plays from the position, and a reset still wins" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 1);
    defer mod.deinit();
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0x01, 0x02, 0x03, 0xFF, 0x00 }));
    try std.testing.expect(mod.setSeq(1, &[_]u8{ 0x01, 0x02, 0x03, 0xFF, 0x00 }));
    try std.testing.expect(mod.setSeq(2, &[_]u8{ 0x01, 0x02, 0x03, 0xFF, 0x00 }));

    var p = SwPlayer.init(mod, 0);
    var fe = FakeEngine{};
    p.seq_req = 2;
    p.seq_request.store(true, .release);
    p.playing.store(true, .release);
    var i: u32 = 0;
    while (i < 20) : (i += 1) p.playerCall(&fe);
    try std.testing.expect(!p.seq_request.load(.acquire));
    for (0..3) |t| {
        try std.testing.expectEqual(@as(u8, 2), p.trackPub(t).seq);
        try std.testing.expectEqual(@as(u8, 3), p.trackPub(t).ptn);
    }

    // both in one call: the full reset (F5) wins the tie
    p.seq_req = 1;
    p.seq_request.store(true, .release);
    p.reset_request.store(true, .release);
    p.playerCall(&fe);
    for (0..3) |t| try std.testing.expectEqual(@as(u8, 0), p.tracks[t].seq_pos);
}

// ------------------------------------------- the .sid's own player
//
// Where the player that SID-Maker puts into a .sid and DUET disagreed once.
// Each test is one cause on a template module.

/// A template with phrases 1-3 set (one per track) and its playing flag up.
fn sidRig(gpa: std.mem.Allocator, rows: [3][]const swmod.Row) !*swmod.SwModule {
    const mod = try swmod.createTemplate(gpa, 1);
    errdefer mod.deinit();
    for (rows, 0..) |r, i| {
        try std.testing.expect(mod.setSeq(i, &[_]u8{ @intCast(i + 1), 0xFF, 0x00 }));
        try std.testing.expect(mod.setPatternRows(i, r));
    }
    return mod;
}

test "s180: a row FX on a track with no instrument reads the voice before's" {
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{} };
    const note = [_]swmod.Row{ .{ .note = 0x30, .ins = 1 }, .{} };
    const fx = [_]swmod.Row{ .{ .note = 0x7E, .ins = 0x60 }, .{} }; // gate off, release 0
    // voices run 3, 2, 1: track 3's instrument is what track 2's `$60` finds
    {
        const mod = try sidRig(gpa, .{ &rest, &fx, &note });
        defer mod.deinit();
        mod.instruments[0].data[swinst.OFF_SR] = 0x8A;
        var p = SwPlayer.init(mod, 0);
        var e = FakeEngine{};
        for (0..3) |_| p.callUngated(&e); // ticks 0, 1, 2
        try std.testing.expectEqual(@as(u8, 0x80), e.regs[7 + 6]);
        try std.testing.expectEqual(@as(u8, 0), p.tracks[1].cur_ins); // still none of its own
        try std.testing.expect(p.chips[0].voices[1].inst == null);
    }
    // ... and on track 3, the first to run, there is no voice before: RAM
    {
        const mod = try sidRig(gpa, .{ &note, &rest, &fx });
        defer mod.deinit();
        mod.instruments[0].data[swinst.OFF_SR] = 0x8A;
        var p = SwPlayer.init(mod, 0);
        var e = FakeEngine{};
        e.regs[14 + 6] = 0x55;
        for (0..3) |_| p.callUngated(&e);
        try std.testing.expectEqual(@as(u8, 0x00), e.regs[14 + 6]);
    }
}

test "s180: a number past the tune's last instrument plays RAM, not the blank slot" {
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{} };
    const note = [_]swmod.Row{ .{ .note = 0x30, .ins = 5 }, .{} };
    const mod = try sidRig(gpa, .{ &note, &rest, &rest });
    defer mod.deinit();
    try std.testing.expect(mod.instruments[4].isBlank());
    var p = SwPlayer.init(mod, 0);
    var e = FakeEngine{};
    e.regs[5] = 0x55;
    for (0..5) |_| p.callUngated(&e);
    // the blank slot's own body is a playable saw: $00/$F4, waveform $21
    try std.testing.expectEqual(@as(u8, 0x00), e.regs[5]);
    try std.testing.expectEqual(@as(u8, 0x00), e.regs[6]);
    try std.testing.expectEqual(@as(u8, 0x00), e.regs[4]);

    // a blank slot BELOW a filled one is in the file, body and all
    mod.instruments[6] = swinst.defaultInstrument();
    p = SwPlayer.init(mod, 0);
    for (0..5) |_| p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 0xF4), e.regs[6]);
    try std.testing.expectEqual(@as(u8, 0x21), e.regs[4]);
}

test "s180: a tempo of 0 reads the row's last byte again, as a note" {
    // Stalker-Bandit_Base_Radio ends on `$10 00`: the track that runs
    // after the FX in the same call falls back to tick 0 and stays there.
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{}, .{} };
    const ins2 = [_]swmod.Row{ .{ .note = 0x30, .ins = 1 }, .{ .note = 0x31, .ins = 0x0A }, .{} };
    const stop = [_]swmod.Row{ .{ .fx = 0x10, .val = 0 }, .{}, .{} };
    const mod = try sidRig(gpa, .{ &ins2, &stop, &rest });
    defer mod.deinit();
    var p = SwPlayer.init(mod, 0);
    var e = FakeEngine{};
    // calls 1, 2: ticks 0, 1; call 3: track 2's tick 2 sets tempo 0, and
    // track 1 (it runs last) reads row 1 instead of starting row 0's note
    for (0..3) |_| p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 0x31), p.tracks[0].cur_not);
    try std.testing.expectEqual(@as(u8, 0x0A), p.tracks[0].cur_ifx);
    for (0..4) |_| { // ... and from now on that row's last byte, the `0A`
        p.callUngated(&e);
        try std.testing.expectEqual(@as(u8, 0x0A), p.tracks[0].cur_not);
        try std.testing.expectEqual(@as(u8, 0), p.tracks[0].cur_ifx);
    }
}

test "s180: PTNPOS inside a row: the walk runs into the next rows, and tick 1 steps a byte" {
    const rows = [_]swmod.Row{
        .{ .note = 0x25, .fx = 0x9C }, // A5 80 9C
        .{ .note = 0x26, .ins = 3 }, // A6 03
        .{ .fx = 0x0D, .val = 0x71 }, // 80 80 0D 71
        .{},
    };
    var t = Track{};
    var r = t.readRow(&rows);
    try std.testing.expectEqual(@as(u8, 0x9C), r.fx);
    // no tick 1: `9C A6 03` = note $1C, ins $26 | bit 7, fx $03 — a big FX,
    // whose value is the next row's first byte
    r = t.readRow(&rows);
    try std.testing.expectEqual(swmod.Row{ .note = 0x1C, .ins = 0x26, .fx = 0x03, .val = 0x80 }, r);
    try std.testing.expectEqual(@as(u8, 2), t.ptn_pos);
    try std.testing.expectEqual(@as(u8, 0), t.ptn_k);

    // a last byte of $70-$77 is a packed rest: $71 = three rows, counted down
    t = .{ .ptn_pos = 2 };
    _ = t.readRow(&rows);
    r = t.readRow(&rows);
    try std.testing.expectEqual(swmod.Row{}, r);
    try std.testing.expectEqual(@as(u8, 2), t.pack_cnt);
}

test "s180: restAgain follows SID-Wizard's packing of a run of rests" {
    // literal, then 9 packed, then the odd one out: rows 1 | 2..10 | 11
    var rows: [13]swmod.Row = @splat(.{});
    rows[0].note = 0x30;
    rows[12].note = 0x31;
    try std.testing.expectEqual(@as(u8, 1), swmod.restAgain(&rows, 1));
    try std.testing.expectEqual(@as(u8, 3), swmod.restAgain(&rows, 2));
    try std.testing.expectEqual(@as(u8, 2), swmod.restAgain(&rows, 10)); // round again
    try std.testing.expectEqual(@as(u8, 11), swmod.restAgain(&rows, 11));
    // behind a $00 value byte the run is packed from its first row
    rows[0] = .{ .fx = 0x10, .val = 0 };
    try std.testing.expectEqual(@as(u8, 2), swmod.restAgain(&rows, 1));
    // and a pattern never opens on a packed rest
    const open = [_]swmod.Row{ .{}, .{}, .{} };
    try std.testing.expectEqual(@as(u8, 0), swmod.restAgain(&open, 0));
    try std.testing.expectEqual(@as(u8, 2), swmod.restAgain(&open, 1));
    try std.testing.expectEqual(@as(u8, 1), swmod.restAgain(&open, 2));
}

test "s180: the tracks are primed from the last to the first, so track 1's volume stands" {
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{} };
    const mod = try sidRig(gpa, .{ &rest, &rest, &rest });
    defer mod.deinit();
    try std.testing.expect(mod.setSeq(0, &[_]u8{ 0xAF, 0x01, 0xFF, 0x00 }));
    try std.testing.expect(mod.setSeq(1, &[_]u8{ 0xA3, 0x02, 0xFF, 0x00 }));
    var p = SwPlayer.init(mod, 0);
    try std.testing.expectEqual(@as(u8, 0x0F), p.seq_volu[0]);
    p.startAt(1); // ... and the same from a row
    try std.testing.expectEqual(@as(u8, 0x0F), p.seq_volu[0]);
}

test "s180: a tempo below the running tick starts the next row at $80, and program 0 is none" {
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{}, .{} };
    // track tempo 1|2 as a FUNK pair: slot 0 is a plain 1, tick 2 is past it
    const funk = [_]swmod.Row{ .{ .fx = 0x14, .val = 0x12 }, .{}, .{} };
    const mod = try sidRig(gpa, .{ &funk, &rest, &rest });
    defer mod.deinit();
    var p = SwPlayer.init(mod, 0);
    var e = FakeEngine{};
    var calls: usize = 0;
    while (calls < 3) : (calls += 1) p.callUngated(&e); // the FX lands on tick 2
    while (p.tracks[0].spd_cnt != 1) : (calls += 1) p.callUngated(&e);
    try std.testing.expectEqual(@as(usize, 129), calls); // ticks 0..127, then tick 0

    const none = [_]swmod.Row{ .{ .fx = 0x12, .val = 0 }, .{}, .{} };
    try std.testing.expect(mod.setPatternRows(0, &none));
    try std.testing.expect(mod.setTempoTable(&[_]u8{ 0x04, 0x85 }));
    p = SwPlayer.init(mod, 0);
    for (0..3) |_| p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 0), p.tracks[0].tmp_base); // still the main pair

    // a FUNK pair opening on 0 matches nothing below the wrap, and from
    // tick $82 on every call is a tick 1: the pattern runs past at a byte
    // a call (nine bytes here: the FX row's end, eight notes)
    var run: [9]swmod.Row = @splat(.{ .note = 0x30 });
    run[0] = .{ .fx = 0x14, .val = 0x05 };
    try std.testing.expect(mod.setPatternRows(0, &run));
    p = SwPlayer.init(mod, 0);
    for (0..0x82) |_| p.callUngated(&e); // ticks 0..$81
    try std.testing.expectEqual(@as(u8, 1), p.tracks[0].ptn_pos);
    p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 2), p.tracks[0].ptn_pos);
    p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 3), p.tracks[0].ptn_pos);
}

test "s180: note FX $7F is the portamento again" {
    const gpa = std.testing.allocator;
    const rest = [_]swmod.Row{ .{}, .{} };
    const fx = [_]swmod.Row{ .{ .note = 0x7F, .ins = 1 }, .{} };
    const mod = try sidRig(gpa, .{ &fx, &rest, &rest });
    defer mod.deinit();
    var p = SwPlayer.init(mod, 0);
    var e = FakeEngine{};
    for (0..3) |_| p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 0xFF), p.chips[0].voices[0].slidevib);
}

test "s180: the resonance FX and the filter jump always reach the first chip" {
    const gpa = std.testing.allocator;
    const mod = try swmod.createTemplate(gpa, 2);
    defer mod.deinit();
    try std.testing.expect(mod.setSeq(3, &[_]u8{ 0x04, 0xFF, 0x00 })); // track 4 = chip 2, voice 1
    try std.testing.expect(mod.setPatternRows(3, &[_]swmod.Row{ .{ .note = 0x30, .ins = 1, .fx = 0xF9 }, .{ .fx = 0x0B, .val = 2 }, .{} }));
    var p = SwPlayer.init(mod, 0);
    var e = FakeEngine{};
    for (0..3) |_| p.callUngated(&e);
    try std.testing.expectEqual(@as(u8, 0x90), p.chips[0].reso_nib);
    try std.testing.expectEqual(@as(u8, 0), p.chips[1].reso_nib);
    const parked = p.chips[1].flt_posi;
    while (p.tracks[3].ui_row != 1) p.callUngated(&e);
    try std.testing.expectEqual(mod.instruments[0].data[swinst.OFF_FLT_PTR] + 6, p.chips[0].flt_posi);
    try std.testing.expectEqual(parked, p.chips[1].flt_posi);
}
