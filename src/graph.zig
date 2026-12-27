//! THE GRAPH IS ONE (block XXI, letter a — s127).
//!
//! Until s127 the tracker built its audio graph TWICE: `buildGraph` in
//! main.zig for the live session and `Job.wireUp` in render.zig for the
//! bounce — one recipe in two copies, and the I.4a gaps (an offline road
//! missing what the live path had) were exactly what two copies cost.
//! This file is the one copy. `Engine` owns everything that renders —
//! the IT player, the SID-Wizard transport, the co-play/hybrid glue,
//! the chips, the DUST and DUSK racks, the send-FX rack, the master
//! chain, the grid's automation layer, the visualizer's and the scope's
//! taps — bound to a document it does NOT own: a `*const song.Song`
//! (XXI.b; the Session's live one, or a Job's shadow copy offline).
//!
//! The device callback and the bounce both drive `render`. The whole
//! diff between the two old assemblies is `Opts` (DESIGN-LIBDUET
//! § 6.2) — the loop law and the keyboard — and nothing else. Files
//! stay where they are: the module boundary is XXI.c.
//! `internal_docs/DESIGN-LIBDUET.md` is the authority; its § 11 records
//! where this letter found the two recipes disagreeing and which side
//! the one recipe took.
//!
//! THE THREADING CONTRACT (SETTLED § XV, DESIGN-LIBDUET § 5.5): exactly
//! ONE thread calls `render`. `create`, `build`, `teardown`, `destroy`,
//! `rebuild`, `setStemSolo` and `setScope` are STRUCTURAL: they require
//! that `render` is not running and will not run until they return —
//! the tracker's `audio.stop()`…`audio.start()` bracket is that
//! guarantee, and a Job is single-threaded by construction. `edited` and
//! `takeFrames` need the same between two renders, and the graph stays up
//! (the tracker's gate, app/gate.zig). Everything
//! else the host may call is a VALUE verb — the transport (`play`,
//! `playOn`, `playFrom`, `playPattern`, `stop`, `rewind`, `pause`,
//! `seek`, `setLoop`), the glances (`setGlances`, `setMute`, `setSolo`),
//! the knobs (`publishRig`, `setGlobalVol`), the keyboard (`noteOn`,
//! `noteOff`, `allNotesOff`, `setJamArmed`) and `position()`: atomics
//! the render thread reads at its next span head, safe beside a
//! running `render` from ONE other thread (XXI.d THE HOST SURFACE).
//! An Engine is heap-pinned and never moves — the players, the wires
//! and the racks point INTO it.
//!
//! THE AUDIO CALLBACK LAW holds for `render`: no lock, no allocation,
//! no I/O. Everything that allocates lives in `build` (reSID's FIR
//! setup, DUSK's frame memory, the FX rack's megabyte).

const std = @import("std");
const atomic64 = @import("atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const itf = @import("it/format.zig");
const pl = @import("player/player.zig");
const dsp = @import("audio/dsp.zig");
const fxm = @import("audio/fx.zig"); // THE SEND FX (M32)
const tapm = @import("audio/tap.zig"); // the visualizer's ring + THE SCOPE's probe (XVIII)
const sid_eng = @import("sid/engine.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const swplayer = @import("sid/swplayer.zig");
const swrig = @import("sid/swrig.zig");
const swhy = @import("sid/swhybrid.zig");
const sidrig = @import("sid/rig.zig");
const dustm = @import("sid/dust.zig"); // DUST (XIII) — the pure core
const dustrack = @import("sid/dustrack.zig"); // ... and its reSID side
const duskm = @import("sid/dusk.zig"); // DUSK (XIV) — the wavetable core
const duskrack = @import("sid/duskrack.zig"); // ... and its frame-memory side
const song_mod = @import("song.zig"); // THE SONG IS ONE (XXI.b) — the document the Engine binds
const events = @import("events.zig"); // XXI.d THE EVENT RING
const inplace = @import("inplace.zig"); // XXIX.B2: the Engine is built through a pointer

// ------------------------------------------------------------ the glue
// Moved verbatim from render.zig (XXI.a), which had them verbatim from
// main.zig (I.4a). The comments are the originals.

/// M7 hybrid glue: HybridSid register writes -> its own engine SID, and
/// the player's span renderer -> engine audio (no lanes; the tracker tick
/// IS the SID frame clock).
pub const HybridWiring = struct {
    pub fn render(ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void {
        const e: *sid_eng.SidEngine = @ptrCast(@alignCast(ctx));
        e.renderAt(out, taps, level); // renders EVERY live chip and sums them
    }
};

/// One chip's write sink: the engine plus WHICH SID inside it. Before the
/// rig there was one hybrid and it could hardwire SID 0; now chip 2's
/// $D404 has to land on the second reSID instance instead of stamping on
/// chip 1's voice 1, so the sink carries the index. Lives in the
/// LiveRig's allocation so the address the audio thread holds is stable
/// for as long as the graph is.
pub const ChipWire = struct {
    engine: *sid_eng.SidEngine,
    idx: usize,

    pub fn write(ctx: *anyopaque, addr: u8, val: u8) void {
        const w: *ChipWire = @ptrCast(@alignCast(ctx));
        w.engine.write(w.idx, addr, val);
    }
};

/// One rigged chip: the driver and the sink it writes through, allocated
/// together so `Player.sids[c]` can point straight at the driver.
pub const RigChip = struct {
    hybrid: swhy.HybridSid = .{},
    wire: ChipWire = undefined,
};

/// The live rig — one RigChip per ACTIVE chip in the project's rig.
/// Parked chips get no allocation, no reSID instance and no CPU.
pub const LiveRig = struct {
    chips: []RigChip = &.{},

    pub fn deinit(self: *LiveRig, a: std.mem.Allocator) void {
        if (self.chips.len > 0) a.free(self.chips);
        self.chips = &.{};
    }
};

/// M8 co-playback glue: the SWM transport rides the IT player's tick
/// spans (call 0 on the tick boundary, multispeed sub-calls at sub-tick
/// offsets), writing into engine SID 0. The render hook doubles as the
/// span/idle audio path AND drains a pending SWM reset while the IT
/// transport is stopped — stop/rewind must silence the chip immediately,
/// not on the next play (playerCall, the usual consumer, no longer runs
/// while the tracker is paused).
pub const CoPlay = struct {
    sw: *swplayer.SwPlayer,
    engine: *sid_eng.SidEngine,
    /// TIGHT (XXXV.3b): the project's switch. Here it moves the whole tune
    /// one tick ahead of the IT half, by a tick more of pre-roll, so it is
    /// read where the pre-roll is: at a start.
    tight: ?*const std.atomic.Value(bool) = null,
    /// ... as this start took it, and whether the tune still stands there.
    ahead: bool = false,
    fresh: bool = false,
    /// THE RING STAYS ON THE ROW: a tune that is a tick ahead tells what it
    /// does one tick later, where its tone is. `held` is one full tick of
    /// every track (a row, a note, two effect bytes) with the call it was
    /// made in; `ring` is null while the first pre-roll runs.
    ring: ?*pl.Player = null,
    calls: u32 = 0,
    held: [4 * swmod.MAX_TRACKS]Held = undefined,
    n_held: usize = 0,

    const Held = struct { call: u32, ev: swplayer.Ev };

    pub fn call(ctx: *anyopaque) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        self.drainReset();
        // the switch was turned since the pre-roll, and nothing has played
        if (self.fresh and self.ahead != self.isTight()) self.startOver();
        self.fresh = false;
        if (self.sw.pattern_request.load(.acquire)) self.startLoop();
        // the song's own tail: the tune knows no end, the IT half's is its own
        if (self.ring) |p| if (p.end_tail > 0 and p.tail_left != null) self.sw.releaseAll();
        self.tellHeld();
        self.sw.playerCall(self.engine);
    }
    pub fn render(ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        self.drainReset();
        // the IT is the clock AND the conductor: its GV/MV level the
        // co-played module too (XIX — a Vxx fades the whole duet)
        self.engine.renderAt(out, taps, level);
    }
    fn drainReset(self: *CoPlay) void {
        if (self.sw.reset_request.swap(false, .acq_rel)) self.startOver();
    }
    fn startOver(self: *CoPlay) void {
        self.sw.setSubtune(self.sw.subtune);
        // gate-offs on EVERY chip the module has: release tails ring
        // out (a co-played .sws left three voices sustaining)
        swplayer.silence(self.sw, self.engine);
        self.leadRoll();
    }
    /// F6's phrases start over, a start like the others. TIGHT gives them the
    /// whole pre-roll, the first call of it takes the request. EXACT leaves
    /// them as they always were: no pre-roll, so two ticks behind the IT half.
    fn startLoop(self: *CoPlay) void {
        self.ahead = self.isTight();
        self.calls = 0;
        self.n_held = 0;
        if (!self.ahead) return;
        for (0..4 * @as(u32, self.sw.module.header.fspeed) - 1) |_| {
            self.tellHeld();
            self.sw.playerCall(self.engine);
        }
    }
    fn isTight(self: *const CoPlay) bool {
        return if (self.tight) |w| w.load(.monotonic) else false;
    }
    /// SW starts a row's note on SPDCNT tick 2 (tick 0/1 are the
    /// fetch/HR spread) — the same two ticks M7's hybrid runs early.
    /// Pre-rolling two FULL ticks at (re)start shifts the whole stream two
    /// tracker ticks forward, so SW note-starts land ON the row ticks,
    /// tight with the PCM drums. Runs on a freshly reset, silent chip: the
    /// slammed lead writes are the first row's HR state, inaudible by
    /// construction.
    ///
    /// 3 x fspeed - 1 calls, not 2 x fspeed: the full tick is the LAST
    /// call of each multispeed group (SwPlayer.callUngated = the export's
    /// frCount), so the pre-roll has to STOP one call short of the third
    /// group — then the next call, the one Player issues ON the tracker
    /// tick boundary, is that third full tick. Unchanged at 1x (2 calls).
    ///
    /// TIGHT: one tick more. The first row's notes have made their silent
    /// first tick when the IT half begins, and every call behind it is the
    /// call it was, one tick ahead.
    fn leadRoll(self: *CoPlay) void {
        self.ahead = self.isTight();
        self.fresh = true;
        self.calls = 0;
        self.n_held = 0;
        const n = (3 + @as(u32, @intFromBool(self.ahead))) * self.sw.module.header.fspeed - 1;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            self.tellHeld();
            self.sw.callUngated(self.engine);
        }
    }

    /// The transport's `EventFn`: on to the ring, or kept for a tick.
    fn swEvent(ctx: *anyopaque, ev: swplayer.Ev) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        if (!self.ahead) return self.tell(ev);
        if (self.n_held == self.held.len) return; // (a tick has no more)
        self.held[self.n_held] = .{ .call = self.calls, .ev = ev };
        self.n_held += 1;
    }
    /// The next call begins: what was made a tick before it is told now.
    fn tellHeld(self: *CoPlay) void {
        self.calls +%= 1;
        var k: usize = 0;
        while (k < self.n_held and self.calls -% self.held[k].call >= self.sw.module.header.fspeed) : (k += 1)
            self.tell(self.held[k].ev);
        std.mem.copyForwards(Held, self.held[0 .. self.n_held - k], self.held[k..self.n_held]);
        self.n_held -= k;
    }
    fn tell(self: *CoPlay, ev: swplayer.Ev) void {
        if (self.ring) |p| pl.Player.swEvent(p, ev);
    }
};

pub fn wireCoPlay(p: *pl.Player, cp: *CoPlay, fspeed: u8) void {
    p.swm_call_fn = CoPlay.call;
    p.swm_call_ctx = cp;
    p.swm_fspeed = fspeed;
    p.sid_render_fn = CoPlay.render;
    p.sid_render_ctx = cp;
    // XXI.d: the SW rows ride the IT player's clock
    cp.sw.event_fn = CoPlay.swEvent;
    cp.sw.event_ctx = cp;
    cp.leadRoll(); // initial start is a "reset" too: align note-starts
    cp.ring = p; // (from here on: the first pre-roll tells nothing)
}

/// Bind a project rig to the player and the engine: one reSID instance,
/// one HybridSid and one write sink per ACTIVE chip, with the rig's chip
/// index used as the engine's SID index throughout (engine.setSid, not
/// addSid — a parked middle chip must not renumber its neighbours).
/// The instrument POOL is shared by every chip, as SID-Wizard's own
/// multi-SID builds share theirs.
pub fn wireHybrid(
    a: std.mem.Allocator,
    p: *pl.Player,
    live: *LiveRig,
    engine: *sid_eng.SidEngine,
    pool: []const swinst.SwInstrument,
    r: *const sidrig.Rig,
    sid_mute: u16,
    chords_src: ?*const []u8,
    chord_bases_src: ?*const [swmod.MAX_CHORDS]u8,
) !void {
    live.deinit(a);
    const n = r.activeCount();
    if (n == 0) return;
    live.chips = try a.alloc(RigChip, n);

    var k: usize = 0;
    for (r.chips, 0..) |c, ci| {
        const model = c.model orelse continue;
        // THE SAMPLING KNOB is the rig's (s64), so every chip this rig
        // builds — live or offline — is built with the one the project
        // saved. A .zon that never touched it says `interpolate`, which
        // is what every render did before, so no oracle row moves.
        try engine.setSid(
            ci,
            @enumFromInt(@intFromEnum(model)),
            @enumFromInt(@intFromEnum(r.quality)),
        );
        const rc = &live.chips[k];
        k += 1;
        rc.wire = .{ .engine = engine, .idx = ci };
        rc.hybrid = .{
            .pool = pool,
            .write_fn = ChipWire.write,
            .write_ctx = &rc.wire,
            // XXI.d: the ring hears this chip's cells through the player
            .event_fn = pl.Player.sdEvent,
            .event_ctx = p,
            .event_idx = @intCast(ci),
            .sid_amount = @intCast(n), // the rig's export target (see swtables.SEQFX)
            // the session's (or the job's) chord table, live (s37)
            .chords_src = chords_src,
            .chord_bases_src = chord_bases_src,
        };
        for (&rc.hybrid.chip.voices) |*v| v.sid_amount = @intCast(n);
        engine.pan[ci].store(c.pan, .monotonic); // the chip's place in the room
        p.sids[ci] = &rc.hybrid;
        p.sid_voice_chan[ci] = c.chans;
    }
    p.sid_mask = r.sdMask();
    p.sid_render_fn = HybridWiring.render;
    p.sid_render_ctx = engine;
    // M17: the project's saved per-voice mutes seed the gate mask, so
    // an offline render honors them exactly like the live session
    // (live sessions recompose glances on top via publishMasks).
    engine.gate_mask.store(sid_mute, .release);
}

/// Give the engine one reSID instance per chip a SW module names — a
/// .sws is two chips, a .swq four, and chip c's writes go to engine SID
/// c (the same index the rig uses, so "chip 2" means one thing all the
/// way down).
///
/// X.2 — THE RIG SAYS WHAT EACH ONE IS. An SW module carries no model
/// and no pan (its `sid_id` bytes are C64 ADDRESS selectors, not chip
/// types), so those are DUET's to choose, and since s58 they live in the
/// session's rig as chips with no channels. `chips` is that inventory:
/// each entry's model wins, its pan is published, and a chip the rig
/// does not describe falls back to `model` centred — which is exactly
/// what every render did before, so a 1SID bounce is unmoved.
pub fn addSwmSids(
    engine: *sid_eng.SidEngine,
    sm: *const swmod.SwModule,
    model: sid_eng.Model,
    chips: ?*const sidrig.Rig,
) !void {
    for (0..sm.chips()) |c| {
        var m = model;
        var pan: i8 = 0;
        // no rig at all (a bare `--render tune.swm`) plays what DUET has
        // always played; a rig brings its own sampling knob (s64)
        var q = sidrig.Quality.interpolate;
        if (chips) |r| {
            if (r.chips[c].model) |cm| m = @enumFromInt(@intFromEnum(cm));
            pan = r.chips[c].pan;
            q = r.quality;
        }
        try engine.setSid(c, m, @enumFromInt(@intFromEnum(q)));
        engine.pan[c].store(pan, .monotonic);
    }
}

// ------------------------------------------------------- the stem laws
// Moved verbatim from render.zig (XXI.a) — they are laws the Engine
// applies (`setSolo`, `setScope`), so they live beside it.

/// A stem selection: render ONE strip, everything else silent. The
/// unit is the console's strip (M18): a pure-PCM channel, or a whole
/// chip (ring/sync neighbours stay inside their stem).
pub const Solo = union(enum) {
    chan: u8,
    chip: u8,
    /// One DUST slot (XIII.b+) — a whole reSID, so it is a stem row of
    /// its own, and every OTHER stem has to mute it or the mix would
    /// carry the synth once per file instead of once.
    syn: u8,
    /// One DUSK slot (XIV.b+) — B8's birth-mask finally has its rows:
    /// the same whole-strip law, a stereo stem out of the balance.
    dusk: u8,
};

/// M39 THE BLOCK BOUNCE: a row strip of ONE pattern plus the four mute
/// masks that ARE the channel selection (selected channels sound,
/// everything else is silent — the s103 mute law's own masks, composed
/// by the caller). Needs a module: the IT transport is the clock.
/// Rows are inclusive and pre-clamped to the pattern by the caller.
pub const BlockScope = struct {
    pattern: u16,
    row0: u16,
    row1: u16,
    /// 0 = CUT at the strip's edge; > 0 = RING (the === sweep + this
    /// many frames of releases/room, see pl.RowLimit).
    tail_frames: u64 = 0,
    /// PCM channels to SILENCE — glance space, bit per pattern channel.
    /// SID-bound channels keep 0 here (their silence is the gate's).
    glance: u64 = 0,
    /// chip*3+voice gate-suppression bits — engine space (12 bits).
    gate: u16 = 0,
    /// DUST slots to mute — slot space, bit per slot 0..3.
    dust: u8 = 0,
    /// DUSK slots to mute — slot space, bit per slot 0..7.
    dusk: u8 = 0,
};

/// M39: turn a channel range (grid channels `lo..hi` INCLUSIVE — the
/// MARK's `Rect.lo/hi` are already channels, not columns) into the
/// four silence masks: selected channels sound, everything else is
/// silent. Each mask lives in its own space (see BlockScope). A null
/// rig (co-play: the chips belong to the SWM transport, never to a
/// pattern channel) gates every chip — the selection is IT-side by
/// construction there. The row fields are left zero for the caller.
pub fn bounceMasks(r: ?sidrig.Rig, lo: usize, hi: usize) BlockScope {
    var sc = BlockScope{ .pattern = 0, .row0 = 0, .row1 = 0 };
    const sd: u64 = if (r) |rg| rg.sdMask() else 0;
    var glance: u64 = 0;
    for (0..sidrig.MAX_CHANNELS) |c| {
        if (c < lo or c > hi) glance |= @as(u64, 1) << @intCast(c);
    }
    // SID-bound channels keep glance 0: their silence is the gate's
    sc.glance = glance & ~sd;
    if (r) |rg| {
        var gate: u16 = 0;
        for (0..sidrig.MAX_SIDS) |chip| {
            for (0..sidrig.VOICES) |v| {
                const ch = rg.chips[chip].chans[v];
                if (ch == sidrig.UNBOUND or ch < lo or ch > hi)
                    gate |= @as(u16, 1) << @intCast(chip * sidrig.VOICES + v);
            }
        }
        sc.gate = gate;
    } else sc.gate = 0xFFF;
    var dust: u8 = 0;
    for (0..sidrig.MAX_DUST) |s| {
        const ch = sidrig.DUST_BASE + s;
        if (ch < lo or ch > hi) dust |= @as(u8, 1) << @intCast(s);
    }
    sc.dust = dust;
    var dusk: u8 = 0;
    for (0..sidrig.MAX_DUSK) |s| {
        const ch = sidrig.DUSK_BASE + s;
        if (ch < lo or ch > hi) dusk |= @as(u8, 1) << @intCast(s);
    }
    sc.dusk = dusk;
    return sc;
}

// ---------------------------------------------------------- the engine

/// How the song ends. `.forever` is the live session's law (the list
/// end wraps, the song never ends — `Player.loop_song`); `.once` is a
/// render's (the VisitedMap: a repeated (order, row, loop-state) ends
/// it, openmpt's RowVisitor law, player.zig); `.times(n)` is `.once`
/// with n extra passes granted before the map's verdict counts —
/// libopenmpt's repeat count (XXI.d). The library's default is `.once`
/// (m64's s129 ruling); the tracker asks for `.forever`. An SWM has no
/// map: it ends when every track halts, whatever the law says.
pub const Loop = union(enum) {
    forever,
    once,
    times: u16,

    /// The player's `loop_req` word: mode | times << 8.
    fn word(self: Loop) u32 {
        return switch (self) {
            .forever => 0,
            .once => 1,
            .times => |n| 1 | (@as(u32, n) << 8),
        };
    }
};

/// DESIGN-LIBDUET § 6.2's diff table, as parameters. Everything else in
/// the two old recipes was the same lines twice.
pub const Opts = struct {
    sample_rate: u32,
    loop: Loop = .once,
    /// THE KEYBOARD. On: chip 0 is built at `create` and kept across
    /// every rebuild (the jam plays through it before any graph exists
    /// — runSession's permanent chip), lane 0 runs at 50 Hz, and a
    /// session that arms no SID of its own sits in `.jam` mode with the
    /// chip enabled. Off: no chip the song does not name, no lane, no
    /// mode — a bounce and a player host build nothing they do not use.
    /// This is the one line of § 6.2 the design read as "always wired":
    /// wiring it always would have put a silent reSID and a 50 Hz span
    /// cut into every pure-IT render (DESIGN-LIBDUET § 11).
    jam: bool = false,
    /// THE SEND FX RACK (XXIX.B4). On (the default, every road the tree
    /// builds): the rack is allocated by the first `build` and kept for
    /// the Engine's life — the Engine as it always was. Off: no build
    /// ever asks for it (about 1.2 MB, most of an IT song's Engine), and
    /// the Engine runs the road an out-of-memory rack always took: no
    /// taps, the room's four send units and their return strips silent,
    /// the dry mix exactly what a rack over the same room with every
    /// unit off renders. Read at every `build`, both ways: a host that
    /// flips it on a live Engine and `rebuild`s gets the rack allocated,
    /// or freed. A plain switch, not an allocation on a send's first use —
    /// ruled the simpler choice (XXIX): DUET POCKET's heap is about
    /// 0.5 MB, under half the rack. A Zig-API option: the C ABI's engine
    /// keeps the default.
    send_fx: bool = true,
};

// What the graph is bound to is a `*const song.Song` (XXI.b): the
// document with an owner. XXI.a's `Bind` was that struct as pointers
// into whoever held the fields; the Song holds them now. Read at
// `build` time, except what the audio thread reads through it forever
// after: the module (patterns, orders, the sample bank), the pool (the
// jam's voices hold pointers into it — GOTCHAS), the room and its
// generation, the chord table's slice (re-read every frame: the buffer
// never moves, a torn length is one of two valid lengths), the two
// patch banks (THE STALE JAM: never a copy). A Song never moves while
// an Engine is bound to it.

/// THE MUTE LAW's inputs (M17 GLANCES + the saved per-voice mutes), in
/// the ENGINE's own words: a strip is a chip, a DUST slot, a DUSK slot
/// or the IT-SUM — the console's 0 / 1..4 / 5..8 / 9..16 numbering is
/// the UI's (ui/mixedit.zig) and stops at the tracker's adapter.
/// Performance state, never saved — except `sid_mute`, the `.zon`'s
/// per-voice bits, which ride the composition because the register
/// funnel takes ONE mask (SETTLED). `publishMasks` composes the four
/// masks (glance / gate / dust / dusk) in ONE place; the return
/// strips' two glances (XI.2) ride along.
pub const Glances = struct {
    it_sum_mute: bool = false,
    chip_mute: [sidrig.MAX_SIDS]bool = @splat(false),
    dust_mute: [sidrig.MAX_DUST]bool = @splat(false),
    dusk_mute: [sidrig.MAX_DUSK]bool = @splat(false),
    /// SOLO by CHANNEL (bit per pattern channel)
    solo_chans: u64 = 0,
    it_sum_solo: bool = false,
    chip_solo: [sidrig.MAX_SIDS]bool = @splat(false),
    dust_solo: [sidrig.MAX_DUST]bool = @splat(false),
    dusk_solo: [sidrig.MAX_DUSK]bool = @splat(false),
    /// SOLO by VOICE (bit chip*3+voice) — the third solo word (s118):
    /// an SW-TRACK column is a chip:voice with NO pattern channel.
    solo_voices: u16 = 0,
    /// The SAVED per-voice SID mutes (bit chip*3+voice) — a `.zon`
    /// room fact (M17 amendment, I.3b).
    sid_mute: u16 = 0,
    /// THE RETURN STRIPS' glances (XI.2): one bit per unit.
    fx_solo: u4 = 0,
    fx_mute: u4 = 0,
    /// A host's PERFORMANCE mutes by CHANNEL and by VOICE (XXI.d
    /// `setMute`): OR'd over the glance mask / the gate mask like the
    /// strip mutes, never saved. The tracker leaves both 0 — its
    /// channel mute is the module's own byte (a document fact) and its
    /// voice mute is `sid_mute`, the `.zon`'s.
    chan_mute: u64 = 0,
    voice_mute: u16 = 0,

    fn soloAny(self: *const Glances) bool {
        if (self.solo_chans != 0 or self.solo_voices != 0 or self.it_sum_solo) return true;
        for (self.chip_solo) |s| if (s) return true;
        for (self.dust_solo) |s| if (s) return true;
        for (self.dusk_solo) |s| if (s) return true;
        return false;
    }
};

/// Where the transport stands (XXI.d, DESIGN-LIBDUET § 5.4): the IT
/// player's published words, or a standalone SWM's track 0 (its
/// `order` is the orderlist position, its `pattern` 1-based — the SW
/// numbers), plus the Engine's output clock and the transport flags.
pub const Position = struct {
    order: u16 = 0,
    pattern: u16 = 0,
    row: u16 = 0,
    tick: u8 = 0,
    speed: u8 = 0,
    tempo: u8 = 0,
    /// Frames rendered since `create` — never reset (the output clock).
    frames: u64 = 0,
    playing: bool = false,
    paused: bool = false,
    ended: bool = false,
};

/// A keyboard note by family (XXI.d `noteOn`/`noteOff`): the IT jam
/// ring (`ins` is the jam code — a 1-based I##/P##, or a sample number
/// with `player.JAM_RAW_SAMPLE`), the SW jam lane (an SW note number,
/// 1 = C-1, and a pool index), a DUST or DUSK slot (an IT note; `patch`
/// 0 = the slot's own patch, else 1-based).
pub const Jam = union(enum) {
    pcm: struct { note: u8, ins: u8 },
    sw: struct { note: u8, ins: usize },
    dust: struct { slot: u8, note: u8, patch: u8 = 0 },
    dusk: struct { slot: u8, note: u8, patch: u8 = 0 },
};

/// What a performance mute or solo aims at (XXI.d `setMute`/`setSolo`):
/// a pattern channel, the IT-SUM strip, a chip strip, a DUST/DUSK slot
/// strip, one chip voice (chip*3+voice), a return strip (the FX unit).
pub const Target = union(enum) {
    channel: u8,
    it_sum,
    chip: u8,
    dust: u8,
    dusk: u8,
    voice: u8,
    fx: u8,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    opts: Opts,

    /// THE DOCUMENT this graph plays — heap-stable for as long as the
    /// graph is built over it (the Session's live Song, or a Job's
    /// shadow copy).
    song: *const song_mod.Song,
    glances: Glances,

    /// The chips (chip 0 permanent under `opts.jam`) + the frame lanes.
    /// BY VALUE and never moved: the wires and the frame_ctx point here.
    sid: sid_eng.SidEngine,
    /// Chip 0 could be built (`opts.jam`); false = no SID at all this
    /// session (runSession's `sid_ok`: reSID refused the rate).
    sid_ok: bool = true,
    /// The one engine FrameFn for the whole graph: jam / song / hybrid.
    sw_rig: swrig.SidRig = .{},
    player: ?*pl.Player = null,
    /// The song-end oracle (`opts.loop == .once`), allocated ONCE per
    /// Engine (~147 KB) and re-wired at every build.
    vmap: ?*pl.VisitedMap = null,
    sw_player: ?*swplayer.SwPlayer = null,
    coplay: ?*CoPlay = null,
    live: LiveRig = .{},
    /// TIGHT (XXXV.3b): the rig's `timing` as the render thread reads it,
    /// once a tick for the SD columns, at a start for a co-play's tune.
    tight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// THE COLUMNS THAT HOLD NO SAMPLES (XXXV.7, `Rig.notSamples`), as the
    /// player reads them, once a row.
    no_samples: atomic64.Value(u64) = atomic64.Value(u64).init(0),
    /// DUST (XIII) — allocated on FIRST ARM and kept for the Engine's
    /// life (a megabyte of chip state is not worth rebuilding for a
    /// file open); re-armed at every build. BORN UNARMED = born
    /// UNALLOCATED. Out of memory is not fatal: no rack means no DUST.
    dust: ?*dustrack.DustRack = null,
    /// DUSK (XIV) — the same rule; its frame memory is rebuilt at every
    /// build, the one place the audio thread is guaranteed not to read.
    dusk: ?*duskrack.DuskRack = null,
    /// THE SEND FX RACK (M32) — about a megabyte of delay lines and tank
    /// buffers, heap-created once per Engine and re-wired at every
    /// build (the PLAYER changes with the graph and the delay counts its
    /// rows off that player's clock). Out of memory is not fatal: no
    /// rack means no sends — and `opts.send_fx = false` asks for that
    /// road on purpose (XXIX.B4). Over a virgin room it is byte-transparent
    /// (`begin` returns false, `taps` is empty, `process` returns —
    /// the M32 TRANSPARENCY PIN), which is why ONE recipe may carry it
    /// where the offline one only built it when a unit was live.
    fx: ?*fxm.FxRack = null,
    master: dsp.MasterChain = .{},
    /// THE AUTOMATION LAYER (M33): the sends the GRID wrote, over the
    /// room's own amounts. The transport is its only writer and it is
    /// never saved — a performance, not a document. The Engine's own:
    /// a bounce starts clean.
    auto: fxm.Auto = .{},
    /// The visualizer's master ring + THE SCOPE's probe (XVIII) — one
    /// per Engine, so two Engines in one process never share a ring.
    tap: tapm.Feed = .{},
    /// THE OUTPUT CLOCK (XXI.d): frames this Engine has rendered since
    /// `create` — stopped, paused and playing alike, never reset by a
    /// transport verb. `position().frames`; the event ring's stamps
    /// (§ 5.3) are in this clock.
    frames: atomic64.Value(u64) = atomic64.Value(u64).init(0),
    /// THE FREEZE (XXI.d `pause`, ruled s129 — a library verb, no
    /// tracker key): `render` emits silence and advances nothing; the
    /// chips keep their registers, an envelope resumes mid-flight.
    paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XXIII.c THE MIXER FLUSH (m64, DESIGN-WEB § 1: *stop is dead
    /// silence, the mixer's tails too*). `stop` and `rewind` kill every
    /// VOICE, but a delay line, a reverb tank and a chorus buffer hold
    /// audio of their own and used to ring out over seconds after the
    /// transport had gone (test1.zon: -12 dB/s). This is the request
    /// that empties them, `silence_request`'s shape: set by the host
    /// verb, taken at the next render span head — the one place the
    /// audio thread owns the mixer's state — so the whole mixer is
    /// dead within one span. A bounce never stops mid-way, so no
    /// render moves.
    flush_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// THE EVENT RING (XXI.d, § 5.3): every dispatch the graph makes —
    /// rows, orders, loops, the end, notes, effects, THE MARKERS —
    /// stamped in `frames`, for ONE host thread to `pop`. Fills and
    /// drops (counted) when nobody drains it — the tracker does not,
    /// yet; a host reads `events.takeDropped()` beside its drain.
    events: events.Ring = .{},

    /// Build the whole graph over `bind`. STRUCTURAL: nothing renders
    /// until this returns. Under `opts.jam` the keyboard's chip 0 is
    /// built first and outlives every content reload — the file dialog
    /// swap only rebuilds the players around the persistent chip.
    pub fn create(gpa: std.mem.Allocator, song: *const song_mod.Song, glances: Glances, opts: Opts) !*Engine {
        const self = try gpa.create(Engine);
        self.initFields(gpa, song, glances, opts);
        errdefer self.destroy();
        if (opts.jam) {
            // one SID (8580 default for SW content, --sid-model
            // overrides) — built with THE SAMPLING KNOB the rig
            // carries (s64): every chip this Engine ever builds is
            _ = self.sid.addSid(
                song.sid_model,
                @enumFromInt(@intFromEnum(song.rig.quality)),
            ) catch {
                self.sid_ok = false;
            };
        }
        // the song-end oracle, on EVERY Engine (~147 KB): `setLoop` may
        // switch a live one to `.once` mid-song, and the map has to be
        // there when it does — the player bypasses it under `.forever`
        self.vmap = try gpa.create(pl.VisitedMap);
        try self.build(song, glances);
        return self;
    }

    /// `create`'s first step: the Engine's own fields IN PLACE (XXIX.B2)
    /// — 280 KB of chips, rings and the scope's probe through the
    /// pointer, every field its declared default. `self.* = .{…}` built
    /// the whole Engine on the stack first and copied constant images of
    /// the tap feed and the event ring. THE PIN's subject.
    fn initFields(self: *Engine, gpa: std.mem.Allocator, song: *const song_mod.Song, glances: Glances, opts: Opts) void {
        inplace.init(self, .{
            .gpa = gpa,
            .opts = opts,
            .song = song,
            .glances = glances,
            .sid = undefined, // ... built in place, next line
        });
        self.sid.init(opts.sample_rate);
    }

    /// Undo `create`: the graph torn down, the racks, the map and the
    /// chips freed, the Engine itself gone. STRUCTURAL. No chip is
    /// SILENCED on the way out — a silence is register writes, and a
    /// register write reaches whatever hook the host installed (the
    /// `--dust-trace` sink), which the host may already have freed by
    /// the time it frees the Engine (s127: the trace road segfaulted
    /// at exit for exactly that). A chip about to be destroyed needs
    /// no gate-off.
    pub fn destroy(self: *Engine) void {
        self.unwire(false);
        const a = self.gpa;
        if (self.dust) |d| {
            d.deinit();
            a.destroy(d);
        }
        if (self.dusk) |d| {
            d.deinit();
            a.destroy(d);
        }
        if (self.fx) |f| a.destroy(f);
        if (self.vmap) |v| a.destroy(v);
        self.sid.deinit();
        a.destroy(self);
    }

    /// The one recipe (main.zig's `buildGraph` + render.zig's
    /// `Job.wireUp`, line for line — the wiring ORDER is the live
    /// graph's, so every live byte survives; the offline road's order
    /// differed only in wires whose order cannot be heard). Precondition:
    /// torn down (or fresh from `create`). `song` and `glances` are the
    /// document and the performance state AS OF NOW — a rebuild after a
    /// content swap reads the swapped content, and the newborn player is
    /// armed with the glances that survive it (s105: a glance survives a
    /// device-stopped rebuild; only the content-replacing roads clear
    /// their words first).
    pub fn build(self: *Engine, song: *const song_mod.Song, glances: Glances) !void {
        self.song = song;
        self.glances = glances;
        const a = self.gpa;
        const rate = self.opts.sample_rate;
        const rig = &song.rig;
        const sw_rig = &self.sw_rig;
        const sid = &self.sid;
        self.tight.store(rig.timing == .tight, .monotonic);
        self.no_samples.store(rig.notSamples(), .monotonic);

        if (song.module) |m| {
            const p = try a.create(pl.Player);
            self.player = p;
            p.init(m, rate);
            p.loop_song = self.opts.loop == .forever;
            p.loop_times = switch (self.opts.loop) {
                .times => |n| n,
                else => 0,
            };
            p.loops_left = p.loop_times;
            // the song-end oracle: (order,row,loop-state) repeats end it
            if (self.vmap) |vm| p.wireVisited(vm);

            p.wireRoom(&song.room, &song.room_gen); // M17: before the device
            p.wireAuto(&self.auto); // M33: ... and where the grid's sends land
            p.wireProbe(&self.tap.probe); // XVIII: ... and the scope's own ring
            // XXI.d: ... the event ring, and the markers it fires
            p.events = &self.events;
            p.markers = &song.markers;
            p.n_markers = &song.n_markers;
            p.tight = &self.tight;
            p.no_samples = &self.no_samples;
        }
        // THE JAM READS THE LIVE ARRAYS, both of them (s44): the loose pool
        // (S##) and the module's own bank (W##), in the rack's order. They
        // used to arrive concatenated into one allocation copied here, and
        // that copy is exactly how far behind the jam fell — an edit to a
        // W## was audible from the song on its next note and never from the
        // keyboard, in every session shape that carries an .swm.
        sw_rig.jam.pool = song.swi_pool.insts;
        sw_rig.jam.bank = if (song.sw_module) |sm| sm.instruments else &.{};
        // the jam auditions the ACTIVE chord table (s37): the module's when
        // an .swm is present, else the session's own — so "nudge a chord,
        // hit a key, HEAR it" works in every session shape
        if (song.sw_module) |sm| {
            sw_rig.jam.chords_src = &sm.chords;
            sw_rig.jam.chord_bases_src = &sm.chord_bases;
        } else {
            sw_rig.jam.chords_src = &song.chords;
            sw_rig.jam.chord_bases_src = &song.chord_bases;
        }
        if (song.sw_module) |sm| {
            const p = try a.create(swplayer.SwPlayer);
            self.sw_player = p;
            p.* = swplayer.SwPlayer.init(sm, song.subtune);
            if (song.module == null) sw_rig.song = p; // lane-driven .song mode
            // the module's chips: a .sws/.swt/.swq needs its OTHER chips
            // (boot only ever made one, and chip 2's writes would land on
            // a null slot in silence) — and ONE recipe gives chip 0 the
            // rig's model, pan and quality too, the way every render
            // always did (XXI.a: the live road kept its permanent chip
            // for a 1SID module and never published the .zon's pan on it)
            if (self.sid_ok) try addSwmSids(sid, sm, song.sid_model, rig);
        }
        // M7 hybrid: the IT player clocks the SID from its tick spans.
        //
        // THE ARMED CHIP IS THE WHOLE TEST (s58). It used to want a
        // NON-EMPTY POOL as well, and that was a leftover from before the
        // slot law: the pool is an ADDRESS SPACE now (36 slots from the
        // first frame), and an instrument appears in it by an in-place
        // EDIT that no graph rebuild follows. So a fresh duet — chip armed,
        // every slot blank — wired no SID at all, and the S## the user then
        // authored in S01 was audible from the JAM (which reads the live
        // array) and silent from the GRID forever after, because nothing
        // ever went back and wired it. `wireHybrid` takes the whole address
        // space, so wiring it EMPTY costs nothing and every slot filled
        // later is live the moment it is filled.
        //
        // EITHER/OR, restated (s58): a co-play session's rig carries the
        // MODULE's chips (model and pan, no channels), so the presence
        // of an `.swm` is what says which half owns the chips. The gate
        // is the rig's own inventory (`activeCount`, the offline road's
        // word; the live road asked the chip-0 channel VIEW, which is
        // the same question on every rig the cockpit can build —
        // DESIGN-LIBDUET § 11).
        if (song.module != null and song.sw_module == null and rig.activeCount() > 0 and self.sid_ok) {
            try wireHybrid(
                a,
                self.player.?,
                &self.live,
                sid,
                song.swi_pool.insts,
                rig,
                glances.sid_mute,
                &song.chords,
                &song.chord_bases,
            );
            sw_rig.it_playing = &self.player.?.playing;
            sw_rig.setMode(.hybrid);
            sid.enabled.store(true, .release);
        }
        if (self.sid_ok) {
            if (self.opts.jam) sid.setLane(swrig.LANE_JAM, 50.0); // jam lane
            if (self.sw_player) |sp| {
                if (song.module != null) {
                    // M8 co-playback: NO song lane — the IT player fires the
                    // SWM calls from its tick spans and renders the engine
                    const cp = try a.create(CoPlay);
                    cp.* = .{ .sw = sp, .engine = sid, .tight = &self.tight };
                    self.coplay = cp;
                    wireCoPlay(self.player.?, cp, song.sw_module.?.header.fspeed);
                    sw_rig.it_playing = &self.player.?.playing;
                    sw_rig.setMode(.hybrid);
                } else {
                    // standalone SWM: the transport on lane 3 at fspeed x 50 Hz
                    sid.setLane(
                        swrig.LANE_SONG,
                        50.0 * @as(f64, @floatFromInt(song.sw_module.?.header.fspeed)),
                    );
                    sw_rig.setMode(.song);
                    // XXI.d: the lane fires the rows — the rack's clock stamps them
                    sp.event_fn = Engine.swEventLane;
                    sp.event_ctx = self;
                }
                sid.enabled.store(true, .release);
            }
            // the boot page is the pattern editor, and JAM mode lives there
            // too — a loose-pool session gets its jam lane warm right away
            // (pageTransitions keeps it in sync on later page moves)
            if (self.opts.jam and sw_rig.getMode() == .off and sw_rig.jam.count() > 0) {
                sw_rig.setMode(.jam);
                sid.enabled.store(true, .release);
            }
            sid.frame_ctx = sw_rig;
            sid.frame_fn = swrig.SidRig.frameFn;
        }
        // XIII — DUST: one reSID instance per ARMED slot, built HERE (the
        // device is stopped through this cycle; reSID's FIR setup
        // allocates). Nothing is created for a session that arms nothing,
        // which is the born-unarmed law made structural rather than
        // promised.
        try self.wireDust();
        // XIV — DUSK: the wavetable synth's slots, the same cycle. The
        // frame memory (mips-to-be) is rebuilt here too, because this is
        // the one place the audio thread is guaranteed not to be reading.
        try self.wireDusk();
        // M17: the whole audio graph joins the room — the engine's chip
        // faders and the MASTER chain read the same Room the player does,
        // and `render` runs the chain after both renderers.
        sid.wireRoom(&song.room, &song.room_gen);
        sid.wireAuto(&self.auto);
        sid.wireProbe(&self.tap.probe);
        self.master.wire(&song.room, &song.room_gen, rate);
        // M32: ... and the SEND FX rack, between the two. It is built ONCE
        // per Engine (a megabyte of delay lines is not worth rebuilding
        // for a file open) and re-wired here, because the PLAYER changes
        // with the graph and the delay counts its rows off that player's
        // clock. Out of memory is not fatal: no rack means no sends, and
        // the room's units simply never sound. `opts.send_fx = false`
        // takes that same road without asking (XXIX.B4): every reader of
        // the rack below and in the player already asks for null.
        if (self.opts.send_fx) {
            if (self.fx == null) {
                if (a.create(fxm.FxRack)) |rack| {
                    rack.init();
                    self.fx = rack;
                } else |_| {}
            }
        } else if (self.fx) |f| {
            // ... and BOTH WAYS: a host that turned the switch off on a
            // live Engine (`opts` is a public field, `rebuild` a public
            // verb) gets its 1.2 MB back and its sends silenced. Safe here,
            // the device-stopped cycle: `unwire` nulled the rack's clock and
            // freed the player that was wired to it, the newborn player is
            // not wired yet, and nothing else keeps the pointer (the chips
            // and the synth racks are handed taps per span). The rack owns
            // no heap of its own.
            a.destroy(f);
            self.fx = null;
        }
        if (self.fx) |rack| {
            rack.wire(&song.room, &song.room_gen, rate);
            rack.clock = if (self.player) |p| &p.snapshot else null;
            if (self.player) |p| p.wireFx(rack);
        }
        // THE GLANCES SURVIVE A REBUILD (s105). Most rebuilds are
        // device-stopped cycles over the SAME content — a pattern length,
        // a .swi load, a sample import, a bounce commit, an undo replay —
        // and this tail used to zero the user's live solo on every one of
        // them (s104's synth-solo hole: SOLO still on the glass, the IT
        // kick back in the room). Only the roads that REPLACE the content
        // clear their words first, because a glance aims at THIS song's
        // channels. `publishMasks` is what arms the newborn player, engine
        // and racks — a newborn Player reads glance_mute as 0 until it
        // lands.
        self.publishMasks();
        // PRIME the gate latch (s104): the masks are all stored before
        // the first render span, but the first TICK's note-ons land
        // before the first span head. Latching now means a masked voice
        // is BORN gated instead of singing one chunk first. Harmless
        // live (the device is stopped; the next span head would have
        // latched the same word), required offline.
        if (self.sid_ok) sid.applyGateMask();
    }

    // ------------------------- an edit under a playing song (XXXV.4, FLOW)
    //
    // A slot's array never moves and a song's memory is freed with the song,
    // so the document may change under a graph that stays up, as long as no
    // `render` runs meanwhile (the tracker's gate, app/gate.zig):
    //
    //     was.take(song);  <the edit>;  engine.edited(&was, moved);
    //
    // and the next span goes on from the very sample. Two things follow the
    // document here: what rings on a P## that holds another sound now ends
    // soft, and a synth slot takes the patch the rig gives it. DUSK's frames
    // are its own copy and come after it (`staleFrames`).

    /// What the player side reads of the slots, as it was before an edit.
    pub const Before = struct {
        samples: [itf.SAMPLES_MAX]itf.Sample,
        n: usize,
        dust: [sidrig.MAX_DUST]u8,
        dusk: [sidrig.MAX_DUSK]u8,

        /// In place: it is 25 KB.
        pub fn take(self: *Before, song: *const song_mod.Song) void {
            const from: []const itf.Sample = if (song.module) |m| m.samples else &.{};
            self.n = @min(from.len, self.samples.len);
            @memcpy(self.samples[0..self.n], from[0..self.n]);
            for (&self.dust, &song.rig.dust) |*to, *sl| to.* = sl.patch;
            for (&self.dusk, &song.rig.dusk) |*to, *sl| to.* = sl.patch;
        }
    };

    /// The edit was a MOVE TO: these two slots changed places, and the numbers
    /// in the patterns, too (`cells`), or not.
    pub const Moved = struct {
        list: enum { sample, instrument, swi, swm_inst, dust, dusk },
        a: u8,
        b: u8,
        cells: bool,
    };

    pub fn edited(self: *Engine, was: *Before, moved: ?Moved) void {
        if (moved) |x| self.renumber(was, x);
        const p = self.player orelse return;
        for (p.mod.samples[0..@min(p.mod.samples.len, was.n)], was.samples[0..was.n]) |*now, *old| {
            const same = now.data.ptr == old.data.ptr and now.data.len == old.data.len and
                now.length == old.length and now.channels == old.channels;
            if (!same) p.replaced(now, old);
        }
        // (a MOVE takes the patch along, whatever its column has picked since)
        if (moved == null) {
            if (self.dust) |d| for (&d.slots, &was.dust, &self.song.rig.dust) |*sl, old, *now| {
                if (now.patch != old) sl.selectPatch(now.patch);
            };
            if (self.dusk) |d| for (&d.slots, &was.dusk, &self.song.rig.dusk) |*sl, old, *now| {
                if (now.patch != old) sl.selectPatch(now.patch);
            };
        }
    }

    fn renumber(self: *Engine, was: *Before, x: Moved) void {
        const pool = self.song.swi_pool.insts.len;
        switch (x.list) {
            .sample => {
                if (@max(x.a, x.b) < was.n) std.mem.swap(itf.Sample, &was.samples[x.a], &was.samples[x.b]);
                if (self.player) |p| p.renumber(.sample, x.a, x.b, x.cells);
            },
            .instrument => if (self.player) |p| p.renumber(.instrument, x.a, x.b, x.cells),
            .swi => {
                for (self.live.chips) |*c| c.hybrid.renumber(x.a, x.b, x.cells);
                self.sw_rig.jam.renumber(x.a, x.b);
            },
            .swm_inst => {
                if (self.sw_player) |sp| sp.renumber(x.a, x.b, x.cells);
                self.sw_rig.jam.renumber(pool + x.a, pool + x.b);
            },
            .dust => if (self.dust) |d| for (&d.slots) |*sl| sl.renumber(x.a, x.b, x.cells),
            .dusk => if (self.dusk) |d| d.renumber(x.a, x.b, x.cells),
        }
    }

    /// The K## that need other frames since the last build or `takeFrames`, a
    /// bit each: another sample, another frame length, other PCM in its P##.
    /// Safe beside a running render, as `makeFrames` is.
    pub fn staleFrames(self: *const Engine) u32 {
        const d = self.dusk orelse return 0;
        return d.stale(&self.song.dusk_bank, if (self.song.module) |m| m.samples else &.{});
    }

    pub const Frames = duskrack.DuskRack.Made;

    pub fn makeFrames(self: *Engine, out: *Frames, which: u32) void {
        if (self.dusk) |d| d.make(out, which, &self.song.dusk_bank, if (self.song.module) |m| m.samples else &.{});
    }

    /// While nobody renders, like `edited`.
    pub fn takeFrames(self: *Engine, made: *Frames) void {
        if (self.dusk) |d| d.take(made);
    }

    /// Undo `build`: silence every chip, unhook the wires, free the
    /// players. STRUCTURAL. Content stays; the racks, the map and the
    /// keyboard's chip survive (their pointers into the dying players
    /// are nulled here) — the road a REBUILD takes.
    pub fn teardown(self: *Engine) void {
        self.unwire(true);
    }

    /// The teardown proper. `silence` = reset every chip and slot so no
    /// held gate survives into the next song (a rebuild); false on the
    /// way to `destroy`, where the chips die anyway and their last
    /// register writes would only reach a hook.
    fn unwire(self: *Engine, silence: bool) void {
        const a = self.gpa;
        const sw_rig = &self.sw_rig;
        const sid = &self.sid;
        // the rack's CLOCK points into the player that is about to be
        // freed — the tail can keep ringing, the pointer may not dangle
        if (self.fx) |rack| rack.clock = null;
        sw_rig.jam.pushAllOff();
        // THE JAM SURVIVES THE CYCLE — it is the one runtime the rebuild
        // does not destroy, and its VOICES hold `*const SwInstrument`
        // captured at note-on. The pool array is about to be freed or
        // realloc'd (delete, NEW, ^D, load), so a ringing voice would
        // render its tail through freed memory on the audio thread (the
        // s36 segfault: SwJam.frame under SidEngine.render). The hard
        // reset runs FIRST thing in the next frame, before any voice
        // renders — the same request the jam-mode exit uses.
        sw_rig.jam.reset_request.store(true, .release);
        sw_rig.song = null;
        sw_rig.it_playing = null;
        sw_rig.jam.pool = &.{};
        sw_rig.jam.bank = &.{}; // the module may die with this cycle too
        // the chord srcs may point into a module about to die — the device
        // is stopped through the cycle, but a nulled pointer cannot dangle
        sw_rig.jam.chords_src = null;
        sw_rig.jam.chord_bases_src = null;
        sw_rig.setMode(.off); // the boot default; build/pageTransitions re-raise
        // XIII: the DUST slots go silent with everything else. The rack
        // SURVIVES the cycle (it is the Engine's, like the FX rack) but
        // its instances are re-armed by the next `wireDust`, and nothing
        // may render between the two.
        if (self.dust) |d| {
            d.enabled.store(false, .release);
            if (silence) d.resetAll();
        }
        // XIV: DUSK's pools go silent the same way; the rack survives, the
        // next wireDusk re-arms and rebuilds the frames.
        if (self.dusk) |d| {
            d.enabled.store(false, .release);
            if (silence) d.resetAll();
        }
        if (self.sid_ok and silence) sid.resetAll(); // no held gates survive into the next song
        sid.enabled.store(false, .release);
        if (self.coplay) |cp| a.destroy(cp);
        self.coplay = null;
        self.live.deinit(a);
        // Chips exist only while a rig asks for them — drop them so a
        // one-chip song doesn't keep paying reSID for three silent ones.
        // SID 0 is the keyboard's permanent chip under `opts.jam` (the
        // jam lane plays through it before any graph exists), so it
        // stays; without the keyboard nothing is permanent.
        if (self.sid_ok) for (0..sidrig.MAX_SIDS) |i| {
            if (i == 0 and self.opts.jam) continue;
            sid.clearSid(i);
        };
        if (self.sw_player) |p| a.destroy(p);
        self.sw_player = null;
        if (self.player) |p| a.destroy(p);
        self.player = null;
    }

    /// `teardown` + `build` over the bind and glances of the last build
    /// — the structural road for a change that moved no document
    /// pointer (a rig switch, a quality change on a host).
    pub fn rebuild(self: *Engine) !void {
        self.teardown();
        self.build(self.song, self.glances) catch |e| {
            self.teardown();
            return e;
        };
    }

    /// XIII — ARM THE DUST SLOTS the rig asks for, and park the rest. Runs
    /// inside the device-stopped cycle (build's own), which is the one
    /// place a reSID instance may be constructed or destroyed.
    fn wireDust(self: *Engine) !void {
        const rig = &self.song.rig;
        const want = rig.dustCount() > 0;
        if (want and self.dust == null) {
            const r = self.gpa.create(dustrack.DustRack) catch return;
            r.init(self.opts.sample_rate);
            r.useAllocator(self.gpa); // XXX — DUST's FM state comes from here
            self.dust = r;
        }
        const rack = self.dust orelse return;
        // XIII.b+ — the console: its knobs travel by generation, so this is
        // wired once and never again (the SidEngine's own contract), and the
        // mask composer publishes the strip glances over it.
        rack.wireRoom(&self.song.room, &self.song.room_gen);
        rack.wireAuto(&self.auto); // XIII.e: ... and the grid's own sends
        rack.wireProbe(&self.tap.probe);
        for (0..sidrig.MAX_DUST) |s| {
            if (rig.dust[s].on) {
                rack.arm(
                    s,
                    &self.song.dust_bank,
                    rig.dust[s].patch,
                    rig.dust[s].model, // XV — the SLOT's chip, not the patch's
                    rig.quality,
                ) catch rack.park(s);
                // XXI.d: the ring hears the slot's cells (an arm rebuilt
                // the slot, so the hook lands after it)
                if (self.player) |p| {
                    rack.slots[s].event_fn = pl.Player.dustEvent;
                    rack.slots[s].event_ctx = p;
                    rack.slots[s].event_slot = @intCast(s);
                }
            } else rack.park(s);
        }
        rack.enabled.store(rack.anyOn(), .release);
        // the PLAYER points at the pure slots (it never learns what reSID
        // is) and renders the rack inside its own spans
        if (self.player) |p| {
            for (0..sidrig.MAX_DUST) |s|
                p.dust[s] = if (rack.on[s]) &rack.slots[s] else null;
            p.dust_mask = rig.dustMask();
            if (rack.anyOn()) {
                p.dust_render_fn = dustrack.DustRack.renderFn;
                p.dust_render_ctx = rack;
            } else {
                p.dust_render_fn = null;
            }
        }
    }

    /// XIV — ARM THE DUSK SLOTS the rig asks for, park the rest, and
    /// REBUILD THE FRAME MEMORY. Runs inside the device-stopped cycle —
    /// `buildSets` allocates and swaps the descriptors sounding notes read,
    /// neither of which the audio thread may witness.
    fn wireDusk(self: *Engine) !void {
        const rig = &self.song.rig;
        const want = rig.duskCount() > 0;
        if (want and self.dusk == null) {
            const r = self.gpa.create(duskrack.DuskRack) catch return;
            r.init(self.opts.sample_rate, self.gpa);
            self.dusk = r;
        }
        const rack = self.dusk orelse return;
        // XIV.b+ — the console: its knobs travel by generation, wired once
        // and never again (wireDust's contract, one bank over); the mask
        // composer publishes the strip glances over it.
        rack.wireRoom(&self.song.room, &self.song.room_gen);
        rack.wireAuto(&self.auto); // XIV.f: ... and the grid's own sends
        rack.wireProbe(&self.tap.probe);
        // the frames: every K## resolved against the LIVE sample bank, on
        // the one road where the swap is safe. A session with no module
        // still gets the built-in table (sample $00 needs no bank).
        rack.buildSets(
            &self.song.dusk_bank,
            if (self.song.module) |m| m.samples else &.{},
        );
        for (0..sidrig.MAX_DUSK) |s| {
            if (rig.dusk[s].on) {
                rack.arm(s, &self.song.dusk_bank, rig.dusk[s].patch) catch rack.park(s);
                if (self.player) |p| { // XXI.d, dust's road one bank over
                    rack.slots[s].event_fn = pl.Player.duskEvent;
                    rack.slots[s].event_ctx = p;
                    rack.slots[s].event_slot = @intCast(s);
                }
            } else rack.park(s);
        }
        rack.enabled.store(rack.anyOn(), .release);
        // the player points at the pure slots and renders the rack inside
        // its own spans (dust's contract, one synth over)
        if (self.player) |p| {
            for (0..sidrig.MAX_DUSK) |s|
                p.dusk[s] = if (rack.on[s]) &rack.slots[s] else null;
            p.dusk_mask = rig.duskMask();
            if (rack.anyOn()) {
                p.dusk_render_fn = duskrack.DuskRack.renderFn;
                p.dusk_render_ctx = rack;
            } else {
                p.dusk_render_fn = null;
            }
        }
    }

    /// Is the IT player driving hybrid chips (the M7 road)?
    pub fn hybridOn(self: *const Engine) bool {
        return self.live.chips.len > 0;
    }

    /// THE LANE-ROAD SW HOOK (XXI.d): a standalone SWM's transport is
    /// fired by the rack's song lane, so its rows are stamped with the
    /// rack's output clock at the lane boundary (`SidEngine.clock`).
    fn swEventLane(ctx: *anyopaque, ev: swplayer.Ev) void {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        self.events.push(.{
            .frame = self.sid.clock,
            .kind = switch (ev.kind) {
                .row => .row,
                .note_on => .note_on,
                .note_off => .note_off,
                .effect => .effect,
            },
            .dialect = .sw,
            .channel = ev.track,
            .tick = 0,
            .order = ev.seq,
            .pattern = ev.ptn,
            .row = ev.row,
            .a = ev.a,
            .b = ev.b,
        });
    }

    // --------------------------------------------------------- the verbs

    /// Start the transport(s) from wherever they stand — the `--play`
    /// road and a render's first frame: `playing` without a reset, so a
    /// fresh graph plays from the top and a scoped one (`setScope`,
    /// which restarts) from its strip. VALUE verb.
    pub fn start(self: *Engine) void {
        if (self.player) |p| p.playing.store(true, .release);
        if (self.sw_player) |sp| sp.playing.store(true, .release);
    }

    /// Has the song ended (the `.once` law, or an SWM whose tracks all
    /// halted) — and has nothing asked it to move since? A transport
    /// verb after the end (`play`, `playOn`, `rewind`, `playFrom`,
    /// `playPattern`, `seek`) is a REQUEST the render thread takes at
    /// its next call, so until that call the Engine is not ended: a
    /// host that asks before every render — the C ABI's road, and
    /// zigplay's callback — could otherwise never render again (s134:
    /// `duet_engine_resume` on an ended song left it dead for good).
    /// An Engine with nothing to play has ended already.
    pub fn ended(self: *const Engine) bool {
        if (self.player) |p| return p.ended and !p.restartPending();
        if (self.sw_player) |sp| return sp.ended() and !sp.reset_request.load(.acquire) and
            !sp.seq_request.load(.acquire);
        return true;
    }

    /// Frames the IT player actually mixed since its last restart — the
    /// sample clock M39's exact cut reads (0 without an IT player).
    pub fn framesMixed(self: *const Engine) u64 {
        return if (self.player) |p| p.frames_done else 0;
    }

    /// XXXV.5b THE EXPORT'S TAIL: `frames` of ringing after the song's own
    /// end. STRUCTURAL and one-shot like `setScope`: a fresh Engine under
    /// `.once`, before its first frame. Without an IT player it does nothing:
    /// a lone SWM has no end.
    pub fn setEndTail(self: *Engine, frames: u64) void {
        if (self.player) |p| p.end_tail = frames;
    }

    /// The frame (of `framesMixed`) the rows ended in, once a tail runs.
    pub fn tailFrom(self: *const Engine) ?u64 {
        return if (self.player) |p| p.tail_from else null;
    }

    // ------------------------------------------ the transport (XXI.d)
    // DESIGN-LIBDUET § 5.1: one verb per thing the tracker already did,
    // the mechanism unchanged — main.zig's `transportStart` /
    // `transportResume` / `transportStop` / `transportRewind` and the
    // two request keys, line for line. Every one is a VALUE verb: a
    // request or a flag the render thread takes at its next span head.

    /// From the top: both transports reset, then run (F5). Ends a
    /// pause — every transport verb does.
    pub fn play(self: *Engine) void {
        if (self.player) |p| {
            p.reset_request.store(true, .release);
            p.playing.store(true, .release);
        }
        if (self.sw_player) |sp| {
            sp.reset_request.store(true, .release);
            sp.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// Carry on from where the transport stands (F7); a transport that
    /// ENDED is reset first, so the key always makes sound. (§ 5.1
    /// spells it `resume`, which is a Zig keyword; the C ABI's
    /// `duet_engine_resume` keeps the design's word.)
    pub fn playOn(self: *Engine) void {
        if (self.player) |p| {
            if (p.ended_atomic.load(.acquire)) p.reset_request.store(true, .release);
            p.playing.store(true, .release);
        }
        if (self.sw_player) |sp| {
            if (sp.ended()) sp.reset_request.store(true, .release);
            sp.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// PLAY FROM HERE: a fresh IT transport whose first tick walks onto
    /// `order` (through the normal path — a `+++` skips, a `---` there
    /// ends the song as it would mid-song) and lands on `row` (XXI.d
    /// packs the row; the tracker's song-page F7 asks for 0). The SWM
    /// half of a co-play resets with it, so the duet stays
    /// deterministic; a standalone SWM plays from its top (its own
    /// position verb is `playSwFrom`).
    pub fn playFrom(self: *Engine, order: u16, row: u16) void {
        if (self.player) |p| {
            p.order_request.store((@as(u32, order) + 1) | (@as(u32, row) << 16), .release);
            p.playing.store(true, .release);
        }
        if (self.sw_player) |sp| {
            sp.reset_request.store(true, .release);
            sp.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// PLAY FROM A POSITION, a standalone SWM's (s179 — F7 on the SWM
    /// SONG face): every track starts at orderlist entry `pos` of the
    /// subtune `sw_player.subtune` names, row 00 — SID-Wizard's
    /// Shift+SPACE then F2, the orderlist FX before `pos` counted
    /// (`SwPlayer.startAt`). In a co-play the IT is the clock and
    /// `playFrom` is the verb, so with an IT player this one does
    /// nothing and answers false; so does an Engine with no SWM.
    pub fn playSwFrom(self: *Engine, pos: u8) bool {
        if (self.player != null) return false;
        const sp = self.sw_player orelse return false;
        sp.seq_req = pos;
        sp.seq_request.store(true, .release);
        sp.playing.store(true, .release);
        self.paused.store(false, .release);
        return true;
    }

    /// Loop ONE IT pattern from `row` (F6's IT half; `startPatternAt`
    /// on the render thread). The SWM half of a co-play is its own
    /// verb, `playSwPatterns` — its "pattern" is one phrase per track
    /// and only the caller's view knows which.
    pub fn playPattern(self: *Engine, pattern: u16, row: u16) void {
        if (self.player) |p| {
            p.pattern_request.store((@as(u32, pattern) + 1) | (@as(u32, row) << 16), .release);
            p.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// Loop the SWM transport's phrases: one 1-based pattern number per
    /// track (a short list leaves the rest at 1; a 0 reads as 1),
    /// polymetric like the tracks themselves. Payload first, flag last
    /// — the drain acquire-swaps before it reads (the s45 rule).
    pub fn playSwPatterns(self: *Engine, ptns: []const u8) void {
        const sp = self.sw_player orelse return;
        for (0..sp.n_tracks) |ti| {
            const n = if (ti < ptns.len) ptns[ti] else 1;
            sp.pattern_req[ti] = @intCast(@min(@max(n, 1), 0x7F));
        }
        sp.pattern_request.store(true, .release);
        sp.playing.store(true, .release);
        self.paused.store(false, .release);
    }

    /// Silence, position KEPT (F8 — the tracker's only pause). THE STOP
    /// KEY KILLS EVERYTHING THAT IS SOUNDING (m64, s83): the transports
    /// stop calling the chips, but a held gate would sustain forever,
    /// so the jam's own all-off, the rig's span-aligned register
    /// silence, the PCM jam's kill and both synth racks' resets ride
    /// along — each taken at its owner's next span head. M33: the
    /// grid's sends live exactly as long as the transport does, so the
    /// automation layer is handed back to the console here. XXIII.c:
    /// and THE MIXER'S TAILS with them — the sends' delay lines and
    /// tanks used to ring on for seconds after the last voice died.
    pub fn stop(self: *Engine) void {
        self.auto.clear();
        if (self.player) |p| p.playing.store(false, .release);
        if (self.sw_player) |sp| sp.playing.store(false, .release);
        self.sw_rig.jam.pushAllOff();
        if (self.sid_ok) self.sid.requestSilence(); // every chip, at the next render head (s136e)
        if (self.player) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
        if (self.dust) |d| d.requestReset();
        if (self.dusk) |d| d.requestReset();
        self.flush_request.store(true, .release); // ... and the mixer (XXIII.c)
        self.paused.store(false, .release);
    }

    /// Stop AND go back to the top (the transports reset silent); the
    /// same chip silence as `stop` — the SWM reset drain silences too,
    /// but hybrid voices and jam tails need the rig's kill as well.
    pub fn rewind(self: *Engine) void {
        if (self.player) |p| {
            p.playing.store(false, .release);
            p.reset_request.store(true, .release);
        }
        if (self.sw_player) |sp| {
            sp.playing.store(false, .release);
            sp.reset_request.store(true, .release);
        }
        self.sw_rig.jam.pushAllOff();
        if (self.sid_ok) self.sid.requestSilence(); // every chip, at the next render head (s136e)
        if (self.player) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
        if (self.dust) |d| d.requestReset();
        if (self.dusk) |d| d.requestReset();
        self.flush_request.store(true, .release); // ... and the mixer (XXIII.c)
        self.paused.store(false, .release);
    }

    /// XXIII.c THE MIXER FLUSH, the audio thread's half: every stage
    /// that HOLDS audio forgets it. The send units and their return
    /// strips (`FxRack.reset` — the offline start's own reset, so a
    /// stopped engine stands exactly where a fresh one does), the
    /// master chain's EQ and dynamics, and the ring memory of the PCM,
    /// chip, DUST and DUSK strips. Called at a span head, before
    /// anything renders into the buses, and the knobs are re-read on
    /// the way out (both resets raise `seen`), so the next play starts
    /// from the room as it stands and not from a ramp.
    fn flushMixer(self: *Engine) void {
        if (self.fx) |f| f.reset();
        self.master.reset();
        if (self.player) |p| p.flushStrips();
        if (self.sid_ok) self.sid.flushStrips();
        if (self.dust) |d| d.flushStrips();
        if (self.dusk) |d| d.flushStrips();
    }

    /// THE FREEZE (s129's ruling: a library verb, no tracker key):
    /// `render` emits silence and advances nothing — the chips keep
    /// their registers, a PCM voice its position, an envelope resumes
    /// mid-flight on `unpause`. A media player's pause; one flag.
    pub fn pause(self: *Engine) void {
        self.paused.store(true, .release);
    }
    pub fn unpause(self: *Engine) void {
        self.paused.store(false, .release);
    }

    /// `playFrom` without `playing`: the IT transport parks on
    /// (`order`, `row`) and `position()` says so at the next render
    /// (a stopped Engine still renders — the idle path); `resume` or
    /// `start` plays from there. A playing transport jumps.
    pub fn seek(self: *Engine, order: u16, row: u16) void {
        if (self.player) |p|
            p.order_request.store((@as(u32, order) + 1) | (@as(u32, row) << 16), .release);
    }

    /// The loop law, live: the player takes the word at its next render
    /// head, and the next `build` starts from it too.
    pub fn setLoop(self: *Engine, l: Loop) void {
        self.opts.loop = l;
        if (self.player) |p| p.loop_req.store(l.word(), .release);
    }

    /// THE LENGTH (§ 5.1 `duration`, libopenmpt's own way): a dry run
    /// of a PRIVATE Engine over the same Song — `.once`, no keyboard —
    /// until the song-end oracle ends it or `cap_frames` is reached.
    /// The answer is the exact frame the IT transport ended on: what
    /// `--render` cuts at, up to its span rounding (§ 7.4's pin, the
    /// bounce's test). A song that never ends reads the cap; an SWM has
    /// no map — it ends when its tracks halt, and then the answer is
    /// the dry run's own frame count (within a 1024-frame buffer).
    /// STRUCTURAL-class: it builds a graph (a DUSK song rebuilds its
    /// frame memory), so never from the render thread, and it costs the
    /// render time of the song at the machine's speed. A host caches it.
    /// The dry run NEVER builds the send-FX rack (XXIX.B5, m64's word):
    /// the rack shapes what a song sounds like, never how long it
    /// plays, so the answer is the one a dry run with the rack gives —
    /// for 1.2 MB less, whatever the host's own `send_fx`.
    pub fn duration(self: *const Engine, cap_frames: u64) !u64 {
        const dry = try Engine.create(self.gpa, self.song, .{ .sid_mute = self.glances.sid_mute }, .{
            .sample_rate = self.opts.sample_rate,
            .loop = .once,
            .jam = false,
            .send_fx = false,
        });
        defer dry.destroy();
        dry.start();
        var buf: [1024 * 2]f32 = undefined;
        var done: u64 = 0;
        while (!dry.ended() and done < cap_frames) : (done += 1024) dry.render(&buf);
        if (!dry.ended()) return cap_frames;
        if (dry.player != null) return dry.framesMixed();
        return dry.frames.load(.monotonic);
    }

    /// Is a transport running? (An ended IT transport has stopped
    /// itself; an SWM whose tracks all halted is still "playing" until
    /// stopped — its `ended` is the tracks' word.)
    pub fn isPlaying(self: *const Engine) bool {
        if (self.player) |p| if (p.playing.load(.acquire)) return true;
        if (self.sw_player) |sp| if (sp.playing.load(.acquire)) return true;
        return false;
    }

    /// Where the transport stands (§ 5.4): the IT player's snapshot
    /// word (tempo/speed/order/pattern/row — the FX rack's clock too)
    /// plus its tick word, or a standalone SWM's track 0, plus the
    /// output clock and the three transport flags. Every field is one
    /// atomic read; sub-buffer precision is the event ring's (§ 5.3).
    pub fn position(self: *const Engine) Position {
        var pos = Position{
            .frames = self.frames.load(.monotonic),
            .paused = self.paused.load(.monotonic),
            .playing = self.isPlaying(),
            .ended = if (self.player) |p|
                p.ended_atomic.load(.acquire)
            else if (self.sw_player) |sp|
                sp.ended()
            else
                true,
        };
        if (self.player) |p| {
            const w = p.snapshot.load(.acquire);
            pos.tempo = @intCast(w >> 56);
            pos.speed = @intCast((w >> 48) & 0xFF);
            pos.order = @intCast((w >> 32) & 0xFFFF);
            pos.pattern = @intCast((w >> 16) & 0xFFFF);
            pos.row = @intCast(w & 0xFFFF);
            pos.tick = p.tick_pub.load(.monotonic);
        } else if (self.sw_player) |sp| {
            const tp = sp.trackPub(0);
            pos.order = tp.seq;
            pos.pattern = tp.ptn;
            pos.row = tp.row;
        }
        return pos;
    }

    // ---------------------------------------- the knobs and the keyboard

    /// XV THE LIVE KNOBS' engine half (main.zig's `publishRigModels` +
    /// the pan stores, moved): every chip's model and pan, DUST's slot
    /// models (the SLOT's chip, m64's s109 ruling) and TIGHT — atomic bytes
    /// the render thread applies at its next span head — and IT CHANNELS,
    /// which counts from the next row (XXXV.7). No device stop,
    /// no handshake, heard mid-note. STRICTLY for a rig whose LIVE set
    /// did not change: which chips and slots exist is `rebuild`'s.
    pub fn publishRig(self: *Engine, r: *const sidrig.Rig) void {
        if (self.sid_ok) for (r.chips, 0..) |c, i| {
            if (c.model) |m| self.sid.setModelAt(i, @enumFromInt(@intFromEnum(m)));
            self.sid.pan[i].store(c.pan, .monotonic);
        };
        if (self.dust) |d| for (r.dust, 0..) |ds, i| {
            d.setModelAt(i, ds.model);
        };
        self.tight.store(r.timing == .tight, .monotonic);
        self.no_samples.store(r.notSamples(), .monotonic);
    }

    /// THE RACK-SILENCE HANDSHAKE's engine half (XV, `hushedResample`):
    /// while hushed, neither rack touches a chip — the caller waits for
    /// the render thread to turn over (the DEVICE's proof, so the
    /// tracker's), then `resample`s, then lets go. A host with no
    /// device treats quality as STRUCTURAL instead (s129: set the rig's
    /// `quality`, `rebuild` between renders) and never calls these.
    pub fn hush(self: *Engine, on: bool) void {
        if (self.sid_ok) self.sid.hush.store(on, .release);
        if (self.dust) |d| d.hush.store(on, .release);
    }

    /// Re-sample every chip on BOTH racks (XV.1: `stepQuality` walked
    /// the SidEngine alone for four sessions) to `want`; false = a chip
    /// refused (reSID validates the clock/rate ratio) and every chip
    /// is back on `back` rather than eight chips half-switched.
    pub fn resample(self: *Engine, want: sidrig.Quality, back: sidrig.Quality) bool {
        var ok = true;
        if (self.sid_ok) ok = self.sid.setSamplingAll(@enumFromInt(@intFromEnum(want)));
        if (self.dust) |d| ok = d.setSamplingAll(@enumFromInt(@intFromEnum(want))) and ok;
        if (!ok) {
            if (self.sid_ok) _ = self.sid.setSamplingAll(@enumFromInt(@intFromEnum(back)));
            if (self.dust) |d| _ = d.setSamplingAll(@enumFromInt(@intFromEnum(back)));
        }
        return ok;
    }

    /// XIX: the song's GLOBAL VOL, live — the road a `Vxx` takes
    /// (`gv_want`, taken at the next render head). The module's own
    /// byte — what a save writes and a restart re-reads — is the
    /// document's, and the caller writes it (`Song`'s module).
    pub fn setGlobalVol(self: *Engine, v: u8) void {
        if (self.player) |p| p.gv_want.store(v, .release);
    }

    /// THE KEYBOARD's arming (main.zig's `pageTransitions`, the engine
    /// half): on, the jam lane is warm — a chipless song sits in `.jam`
    /// mode with the chip enabled; off, every jam voice is released and
    /// a song with no transport of its own lets the chip sleep. The
    /// hybrid and song modes are the graph's and stay.
    pub fn setJamArmed(self: *Engine, on: bool) void {
        if (!self.sid_ok) return;
        const rig = &self.sw_rig;
        if (on) {
            rig.jam.reset_request.store(true, .release);
            if (rig.song == null and rig.getMode() != .hybrid) rig.setMode(.jam);
            self.sid.enabled.store(true, .release);
        } else {
            rig.jam.pushAllOff();
            if (rig.song == null and rig.getMode() != .hybrid) {
                rig.setMode(.off);
                self.sid.enabled.store(false, .release);
            }
        }
    }

    /// A note through the keyboard's road of its family (§ 5.1's
    /// `noteOn` — a game's "instruments as SFX"): the IT jam ring, the
    /// SW jam lane, a DUST or DUSK slot's own queue. False = the family
    /// has no rack or player in this graph (the receipt is the
    /// caller's).
    pub fn noteOn(self: *Engine, j: Jam) bool {
        switch (j) {
            .pcm => |n| {
                const p = self.player orelse return false;
                p.jamPush(true, n.note, n.ins);
            },
            .sw => |n| {
                if (!self.sid_ok) return false;
                self.sw_rig.jam.pushNoteOn(n.note, n.ins);
            },
            .dust => |n| {
                const d = self.dust orelse return false;
                if (n.slot >= sidrig.MAX_DUST) return false;
                d.slots[n.slot].pushNoteOn(n.note, n.patch);
            },
            .dusk => |n| {
                const d = self.dusk orelse return false;
                if (n.slot >= sidrig.MAX_DUSK) return false;
                d.slots[n.slot].pushNoteOn(n.note, n.patch);
            },
        }
        return true;
    }

    /// ... and its release. A DUST/DUSK off reaches EVERY slot (the
    /// tracker's road: a key does not remember which slot held it, and
    /// a slot without the note ignores the off); `slot`/`patch`/`ins`
    /// are not read.
    pub fn noteOff(self: *Engine, j: Jam) void {
        switch (j) {
            .pcm => |n| if (self.player) |p| p.jamPush(false, n.note, 0),
            .sw => |n| if (self.sid_ok) self.sw_rig.jam.pushNoteOff(n.note),
            .dust => |n| if (self.dust) |d| {
                for (&d.slots) |*sl| sl.pushNoteOff(n.note);
            },
            .dusk => |n| if (self.dusk) |d| {
                for (&d.slots) |*sl| sl.pushNoteOff(n.note);
            },
        }
    }

    /// The panic: every jam voice of every family released (the
    /// tracker's `insKillNotes`) — the transport is not touched.
    pub fn allNotesOff(self: *Engine) void {
        self.sw_rig.jam.pushAllOff();
        if (self.player) |p| p.jamPush(false, pl.JAM_OFF_ALL, 0);
        if (self.dust) |d| for (&d.slots) |*sl| sl.pushAllOff();
        if (self.dusk) |d| for (&d.slots) |*sl| sl.pushAllOff();
    }

    /// A performance mute by target (§ 5.1's `setMute`): a channel, the
    /// IT-SUM, a chip, a DUST/DUSK slot, a chip voice, a return strip —
    /// the four masks recomposed in the one place. A host's door; the
    /// tracker composes its own `Glances` (it also mutes channels in
    /// the DOCUMENT, which this does not).
    pub fn setMute(self: *Engine, target: Target, on: bool) void {
        const g = &self.glances;
        switch (target) {
            .channel => |c| g.chan_mute = setBit(u64, g.chan_mute, c, on),
            .it_sum => g.it_sum_mute = on,
            .chip => |c| if (c < sidrig.MAX_SIDS) {
                g.chip_mute[c] = on;
            },
            .dust => |s| if (s < sidrig.MAX_DUST) {
                g.dust_mute[s] = on;
            },
            .dusk => |s| if (s < sidrig.MAX_DUSK) {
                g.dusk_mute[s] = on;
            },
            .voice => |v| g.voice_mute = setBit(u16, g.voice_mute, v, on),
            .fx => |u| g.fx_mute = setBit(u4, g.fx_mute, u, on),
        }
        self.publishMasks();
    }

    /// A performance solo by the same targets — the tracker's SOLO
    /// set (`solo_chans`, the strip solos, `solo_voices`, `fx_solo`)
    /// through one door. Any solo anywhere silences everything not
    /// soloed (THE MUTE LAW's composition, `publishMasks`).
    pub fn setSolo(self: *Engine, target: Target, on: bool) void {
        const g = &self.glances;
        switch (target) {
            .channel => |c| g.solo_chans = setBit(u64, g.solo_chans, c, on),
            .it_sum => g.it_sum_solo = on,
            .chip => |c| if (c < sidrig.MAX_SIDS) {
                g.chip_solo[c] = on;
            },
            .dust => |s| if (s < sidrig.MAX_DUST) {
                g.dust_solo[s] = on;
            },
            .dusk => |s| if (s < sidrig.MAX_DUSK) {
                g.dusk_solo[s] = on;
            },
            .voice => |v| g.solo_voices = setBit(u16, g.solo_voices, v, on),
            .fx => |u| g.fx_solo = setBit(u4, g.fx_solo, u, on),
        }
        self.publishMasks();
    }

    fn setBit(comptime T: type, word: T, bit: u8, on: bool) T {
        if (bit >= @bitSizeOf(T)) return word;
        const m: T = @as(T, 1) << @intCast(bit);
        return if (on) word | m else word & ~m;
    }

    /// THE MUTE LAW's front door: remember the performance state and
    /// land it — four masks, one composer. VALUE verb: the audio thread
    /// takes each mask at its next span head (`chan_setup_gen` for the
    /// PCM side, the gate latch for the chips, the racks' own words).
    pub fn setGlances(self: *Engine, g: Glances) void {
        self.glances = g;
        self.publishMasks();
    }

    /// THE MUTE LAW (main.zig's `publishMixMasks`, moved): the strip
    /// mutes, the SOLO set and the saved per-voice bits composed into
    /// the player's glance mask, the engine's gate mask and the two
    /// racks' slot masks. A muted DUST/DUSK slot still renders and
    /// advances — only its arrival is dropped (a whole-instance strip
    /// mutes at the strip, not at the funnel); a masked SID voice keeps
    /// its oscillator (the funnel forces GATE low). Store-only: no
    /// register is touched here, so it is safe beside a running render.
    fn publishMasks(self: *Engine) void {
        const g = &self.glances;
        const rig = &self.song.rig;
        const solo_any = g.soloAny();
        // PCM channels = everything the rig does NOT bind to a chip (the
        // sdMask) — free-form rigs put voices below SD_BASE, so the mask
        // is the truth, never the home arithmetic
        const sd = rig.sdMask();
        var glance: u64 = 0;
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            if ((sd >> @intCast(chan)) & 1 == 1) continue; // engine's job
            var sup = g.it_sum_mute or (g.chan_mute >> @intCast(chan)) & 1 == 1;
            if (solo_any and (g.solo_chans >> @intCast(chan)) & 1 == 0 and
                !g.it_sum_solo) sup = true;
            if (sup) glance |= @as(u64, 1) << @intCast(chan);
        }
        var gate: u16 = 0;
        for (0..sidrig.MAX_SIDS) |c| {
            for (0..sidrig.VOICES) |v| {
                // the saved fact is the .zon's per-voice bit (the .it's
                // bit 7 on SID-bound channels is the pan-disable
                // interchange convention, stripped at load — see
                // song.takeBackPanMute); solo still speaks CHANNELS, and the
                // chip:voice -> channel truth is the RIG's binding
                var sup = g.chip_mute[c] or
                    ((g.sid_mute | g.voice_mute) >> @intCast(c * 3 + v)) & 1 == 1;
                const ch: usize = rig.chips[c].chans[v];
                if (solo_any) {
                    const chan_solo = ch < itf.MAX_CHANNELS and
                        (g.solo_chans >> @intCast(ch)) & 1 == 1;
                    const strip_solo = g.chip_solo[c];
                    // ... and the voice's OWN bit (s118): how an SW track
                    // solos, its chip being file-owned and `ch` UNBOUND
                    const voice_solo =
                        (g.solo_voices >> @intCast(c * 3 + v)) & 1 == 1;
                    if (!chan_solo and !strip_solo and !voice_solo) sup = true;
                }
                if (sup) gate |= @as(u16, 1) << @intCast(c * 3 + v);
            }
        }
        // XIII.b+ — DUST's four strips: a whole reSID each, so the mute is
        // the STRIP's, not a voice gate. A muted slot still renders and
        // still advances; only its arrival in the bus is dropped.
        var dmask: u8 = 0;
        for (0..sidrig.MAX_DUST) |s| {
            var sup = g.dust_mute[s];
            if (solo_any) {
                // the chip branch's own rule: a slot survives a solo if its
                // STRIP is soloed or its COLUMN is (the fixed home says
                // which channel that is)
                const ch = sidrig.DUST_BASE + s;
                const chan_solo = (g.solo_chans >> @intCast(ch)) & 1 == 1;
                if (!chan_solo and !g.dust_solo[s]) sup = true;
            }
            if (sup) dmask |= @as(u8, 1) << @intCast(s);
        }
        // XIV.b+ — DUSK's eight, the same composition one bank over (its
        // mask predates its rows: letter a's stem sets already used it).
        var kmask: u8 = 0;
        for (0..sidrig.MAX_DUSK) |s| {
            var sup = g.dusk_mute[s];
            if (solo_any) {
                const ch = sidrig.DUSK_BASE + s;
                const chan_solo = (g.solo_chans >> @intCast(ch)) & 1 == 1;
                if (!chan_solo and !g.dusk_solo[s]) sup = true;
            }
            if (sup) kmask |= @as(u8, 1) << @intCast(s);
        }
        if (self.player) |p| {
            p.glance_mute.store(glance, .monotonic);
            _ = p.chan_setup_gen.fetchAdd(1, .release);
        }
        self.sid.gate_mask.store(gate, .release);
        if (self.dust) |d| d.mute.store(dmask, .release);
        if (self.dusk) |d| d.mute.store(kmask, .release);
        if (self.fx) |rack| {
            rack.solo.store(g.fx_solo, .monotonic);
            rack.mute.store(g.fx_mute, .monotonic);
        }
    }

    /// THE STEM SELECTION (M18): mute masks over everything but the
    /// strip. PCM channels via glance_mute (a muted voice still advances
    /// bit-for-bit — stems stay sample-aligned); SID via the gate mask
    /// at the register funnel. SID-BOUND pattern channels keep their
    /// glance bits 0 — their audio lives behind the gate mask, not the
    /// PCM path. STRUCTURAL and one-shot: a fresh Engine, before its
    /// first render (the gate latch is primed here — s104); a later
    /// `setGlances` would recompose over it. (Was `setSolo` until
    /// XXI.d, when the performance solo by target took the name.)
    pub fn setStemSolo(self: *Engine, so: Solo) void {
        const sd: u64 = if (self.player) |p| p.sid_mask else 0;
        const all: u64 = ~@as(u64, 0);
        // XIII.b+ — DUST is on its own stem rows, so every OTHER
        // row silences all four slots: a synth that played in every
        // stem would be in the sum four times over. `.syn` below
        // keeps exactly one.
        if (self.dust) |d| d.mute.store(0b1111, .release);
        // ... and DUSK's eight the same way (the mask predates its
        // rows — B8 took it at letter a so a stem set could refuse
        // to smear a synth it could not yet isolate).
        if (self.dusk) |d| d.mute.store(0xFF, .release);
        switch (so) {
            .syn => |sl| {
                if (self.player) |p| {
                    p.glance_mute.store(all & ~sd, .monotonic);
                    _ = p.chan_setup_gen.fetchAdd(1, .release);
                }
                self.sid.gate_mask.store(0xFFF, .release);
                if (self.dust) |d|
                    d.mute.store(0b1111 & ~(@as(u8, 1) << @intCast(sl)), .release);
            },
            // XIV.b+ — a DUSK stem: every PCM channel glanced off,
            // every chip gated, DUST whole-muted (above), and the
            // one slot's bit cleared out of DUSK's own mask
            .dusk => |sl| {
                if (self.player) |p| {
                    p.glance_mute.store(all & ~sd, .monotonic);
                    _ = p.chan_setup_gen.fetchAdd(1, .release);
                }
                self.sid.gate_mask.store(0xFFF, .release);
                if (self.dusk) |d|
                    d.mute.store(0xFF & ~(@as(u8, 1) << @intCast(sl)), .release);
            },
            .chan => |c| {
                if (self.player) |p| {
                    const keep = @as(u64, 1) << @intCast(c);
                    p.glance_mute.store((all & ~keep) & ~sd, .monotonic);
                    _ = p.chan_setup_gen.fetchAdd(1, .release);
                }
                self.sid.gate_mask.store(0xFFF, .release);
            },
            .chip => |k| {
                if (self.player) |p| {
                    p.glance_mute.store(all & ~sd, .monotonic);
                    _ = p.chan_setup_gen.fetchAdd(1, .release);
                }
                const kk: u4 = @intCast(k);
                const gate: u16 = 0xFFF & ~(@as(u16, 0b111) << (kk * 3));
                // the saved per-voice mutes still apply INSIDE the
                // solo'd chip — a muted voice is an editorial fact
                self.sid.gate_mask.store(gate | self.glances.sid_mute, .release);
            },
        }
        if (self.sid_ok) self.sid.applyGateMask(); // the s104 prime, again
    }

    /// M39 THE BLOCK BOUNCE: F3 of the strip with everything unselected
    /// muted. The masks land exactly as the stem road above lands its
    /// solo; the row strip is the player's own RowLimit law (set AFTER
    /// startPatternAt — restart wipes it). STRUCTURAL and one-shot, like
    /// `setSolo`; needs an IT player (the transport is the clock).
    pub fn setScope(self: *Engine, sc: BlockScope) void {
        if (self.player) |p| {
            p.startPatternAt(sc.pattern, sc.row0);
            p.row_limit = .{
                .pat = sc.pattern,
                .last = sc.row1,
                .expect = sc.row0,
                .tail_frames = sc.tail_frames,
            };
            p.glance_mute.store(sc.glance, .monotonic);
            _ = p.chan_setup_gen.fetchAdd(1, .release);
        }
        self.sid.gate_mask.store(sc.gate, .release);
        if (self.dust) |d| d.mute.store(sc.dust, .release);
        if (self.dusk) |d| d.mute.store(sc.dusk, .release);
        if (self.sid_ok) self.sid.applyGateMask(); // the s104 prime, again
    }

    // -------------------------------------------------------- the render

    /// The audio path, the callback's and the bounce's alike, function
    /// for function: zero the bus, `fx.begin` → the player (the chips,
    /// DUST and DUSK render INSIDE its tick spans) or the engine alone
    /// (the player-less roads: a standalone SWM, the keyboard in a
    /// chipless song) → `fx.process` → the master chain → the
    /// visualizer's tap. Interleaved stereo f32, ANY length: a host
    /// buffer longer than the FX bus (`fx.FX_SPAN`, twice THE SPAN —
    /// both compile-time sizes since XXIX.B5) is sliced here, so the
    /// rack never has to refuse a span whole, and every stage below
    /// slices its own work at THE SPAN, its buffers' size. ONE thread;
    /// no lock, no allocation.
    pub fn render(self: *Engine, out: []f32) void {
        if (self.paused.load(.acquire)) {
            // THE FREEZE: silence out, nothing advanced — the output
            // clock alone moves (the device took these frames)
            @memset(out, 0);
            self.tap.master.push(out);
            _ = self.frames.fetchAdd(out.len / 2, .monotonic);
            return;
        }
        var off: usize = 0;
        while (off < out.len) {
            const n: usize = @min(out.len - off, fxm.FX_SPAN * 2);
            self.renderSpan(out[off .. off + n]);
            _ = self.frames.fetchAdd(n / 2, .monotonic);
            off += n;
        }
    }

    fn renderSpan(self: *Engine, out: []f32) void {
        @memset(out, 0);
        // XXIII.c: a stop's mixer flush, taken here — before a single
        // send is written and before the rack reads its knobs
        if (self.flush_request.swap(false, .acq_rel)) self.flushMixer();
        const frames = out.len / 2;
        // the output clock at this span's head — the ring's stamps are
        // this plus the tick's offset inside the span (XXI.d)
        const base = self.frames.load(.monotonic);
        if (self.player) |p| p.clock_base = base;
        self.sid.clock_base = base;
        var taps = fxm.Taps{};

        if (self.fx) |f| {
            if (f.begin(frames)) taps = f.taps(0, frames);
        }
        if (self.player) |p| p.render(out);
        // hybrid/co-play: the player renders the engine inside its spans;
        // everywhere else the engine renders here — the keyboard's chip
        // beside a chipless song, the lane-driven SWM transport
        if (!self.hybridOn() and self.coplay == null) self.sid.render(out, taps);
        if (self.fx) |f| f.process(out);
        self.master.process(out);
        // final mix -> the visualizer's lock-free tap (PCM + SID alike)
        self.tap.master.push(out);
    }
};

// ------------------------------------------------------------- tests

const t = std.testing;

fn testModule(gpa: std.mem.Allocator) !*itf.Module {
    const m = try itf.Module.createSeeded(gpa, "graph-test");
    errdefer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 0] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 1] = .{ .note = 57, .ins = 1 };
    return m;
}

/// A test's own document: a Song owning the module (XXI.b — the
/// pinned pieces XXI.a's test doc carried are the Song's fields now).
fn testSong(gpa: std.mem.Allocator) !*song_mod.Song {
    const m = try testModule(gpa);
    errdefer m.deinit();
    const doc = try song_mod.Song.create(gpa);
    doc.module = m;
    return doc;
}

test "XXIX.B2: the Engine built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig): `create`'s own first step against the
    // literal it replaced (and the SID engine's literal inside it),
    // different garbage under each, `undefined` skipped.
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const a = try gpa.create(Engine);
    defer gpa.destroy(a);
    const b = try gpa.create(Engine);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    const opts: Opts = .{ .sample_rate = 44100, .jam = true };
    a.initFields(gpa, doc, .{ .sid_mute = 3 }, opts);
    b.* = .{ .gpa = gpa, .opts = opts, .song = doc, .glances = .{ .sid_mute = 3 }, .sid = undefined };
    b.sid = .{ .sample_rate = 44100 };
    for (&b.sid.chip_dc) |*d| d.config(44100);
    try inplace.expectSame(Engine, a, b);
}

test "graph: two Engines in one process do not share a tap (DESIGN-LIBDUET § 7.4)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const a = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer a.destroy();
    const b = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer b.destroy();
    a.start();
    var buf: [1024 * 2]f32 = undefined;
    a.render(&buf);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.05); // the beep sounds
    // a's ring holds the render, b's holds nothing at all
    try t.expectEqual(@as(u64, 1024), a.tap.master.wpos.load(.acquire));
    try t.expectEqual(@as(u64, 0), b.tap.master.wpos.load(.acquire));
    // ... and a probe armed on one is not armed on the other
    _ = a.tap.probe.arm(.it_chan, 0);
    try t.expect(a.tap.probe.armed() != 0);
    try t.expectEqual(@as(u32, 0), b.tap.probe.armed());
}

test "graph: render is the same bytes whether the host asks in one span or many" {
    // the chunk-independence pin's first half (XXI.d makes it a law
    // for every road): a pure-PCM song rendered in 4096-frame spans and
    // in 64-frame spans lands the same samples
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const big = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer big.destroy();
    const small = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer small.destroy();
    big.start();
    small.start();
    const a = try gpa.alloc(f32, 4096 * 2);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, 4096 * 2);
    defer gpa.free(b);
    big.render(a);
    var off: usize = 0;
    while (off < b.len) : (off += 64 * 2) small.render(b[off .. off + 64 * 2]);
    try t.expectEqualSlices(f32, a, b);
}

test "graph: the mute law composes the four masks in one place" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    doc.rig.chips[0].model = .mos8580; // chip 0 at its home, 52..54
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer eng.destroy();
    try t.expect(eng.hybridOn());
    // nothing soloed, nothing muted: every mask clear
    try t.expectEqual(@as(u64, 0), eng.player.?.glance_mute.load(.monotonic));
    try t.expectEqual(@as(u16, 0), eng.sid.gate_mask.load(.acquire));
    // solo channel 1: every other PCM channel glanced, every chip voice
    // gated (the mask speaks all twelve voices, parked chips included —
    // a write to a parked slot is a no-op in the engine) — and the SD
    // channels keep glance 0 (their silence is the gate's)
    var g = Glances{ .solo_chans = 1 << 1 };
    eng.setGlances(g);
    const glance = eng.player.?.glance_mute.load(.monotonic);
    try t.expect(glance & (1 << 1) == 0);
    try t.expect(glance & (1 << 0) != 0);
    try t.expect(glance & doc.rig.sdMask() == 0);
    try t.expectEqual(@as(u16, 0xFFF), eng.sid.gate_mask.load(.acquire));
    // the saved per-voice bit rides the composition with no solo at all
    g = .{ .sid_mute = 0b010 };
    eng.setGlances(g);
    try t.expectEqual(@as(u16, 0b010), eng.sid.gate_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), eng.player.?.glance_mute.load(.monotonic));
    // a chip strip solo keeps its own three voices, gates the other
    // nine and drops every PCM channel
    g = .{ .chip_solo = .{ true, false, false, false } };
    eng.setGlances(g);
    try t.expectEqual(@as(u16, 0xFF8), eng.sid.gate_mask.load(.acquire));
    try t.expect(eng.player.?.glance_mute.load(.monotonic) & 1 != 0);
    // ... and a rebuild re-arms the newborn player with the same words
    try eng.rebuild();
    try t.expect(eng.player.?.glance_mute.load(.monotonic) & 1 != 0);
}

test "graph: the keyboard's chip is permanent under opts.jam and absent without" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const bare = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer bare.destroy();
    try t.expect(bare.sid.sids[0] == null);
    try t.expectEqual(swrig.SidRig.Mode.off, bare.sw_rig.getMode());
    try t.expect(!bare.sid.enabled.load(.acquire));
    const keys = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .jam = true });
    defer keys.destroy();
    try t.expect(keys.sid.sids[0] != null);
    try t.expect(keys.sid.lanes[swrig.LANE_JAM].active);
    // the address space is 36 slots wide from the first frame, so a
    // chipless song sits in jam mode — the loose-pool session's warm lane
    doc.swi_pool.insts[0] = swinst.defaultInstrument();
    doc.swi_pool.insts[1] = swinst.defaultInstrument();
    keys.teardown();
    try keys.build(doc, .{});
    try t.expectEqual(swrig.SidRig.Mode.jam, keys.sw_rig.getMode());
    try t.expect(keys.sid.sids[0] != null); // survived the cycle
}

// ------------------------------------------- XXI.d THE HOST SURFACE's pins

/// The test song's row length at its 6/125 clock (frames), and one
/// pass of its 64-row pattern.
const ROW_FRAMES: u64 = 6 * 960;
const PASS_FRAMES: u64 = 64 * ROW_FRAMES;

fn renderUntilEnded(eng: *Engine, cap: u64) u64 {
    var buf: [1024 * 2]f32 = undefined;
    var done: u64 = 0;
    while (!eng.ended() and done < cap) : (done += 1024) eng.render(&buf);
    return eng.framesMixed();
}

test "host: playFrom(order, row) lands on the row; seek parks there and position says so (§ 7.4)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer eng.destroy();
    var buf: [64 * 2]f32 = undefined;
    eng.playFrom(0, 8);
    eng.render(&buf);
    var pos = eng.position();
    try t.expect(pos.playing);
    try t.expectEqual(@as(u16, 8), pos.row);
    try t.expectEqual(@as(u16, 0), pos.order);
    try t.expectEqual(@as(u64, 64), pos.frames);
    // a row past the pattern's end is 0 (incrementOrder's own clamp)
    eng.playFrom(0, 200);
    eng.render(&buf);
    try t.expectEqual(@as(u16, 0), eng.position().row);
    // seek while STOPPED: the transport parks, the word says where,
    // nothing plays — and playOn starts exactly there
    eng.stop();
    eng.seek(0, 16);
    eng.render(&buf);
    pos = eng.position();
    try t.expect(!pos.playing);
    try t.expectEqual(@as(u16, 16), pos.row);
    try t.expectEqual(@as(u16, 0), pos.pattern);
    eng.playOn();
    eng.render(&buf);
    pos = eng.position();
    try t.expect(pos.playing);
    try t.expectEqual(@as(u16, 16), pos.row);
    // ... and a pattern loop from a row
    eng.playPattern(0, 4);
    eng.render(&buf);
    try t.expectEqual(@as(u16, 4), eng.position().row);
}

test "host: pause is silence that advances nothing, and the continuation is the straight render" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const a = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer a.destroy();
    const b = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer b.destroy();
    const N = 4096 * 2;
    const straight = try gpa.alloc(f32, N * 2);
    defer gpa.free(straight);
    const paused = try gpa.alloc(f32, N);
    defer gpa.free(paused);
    const after = try gpa.alloc(f32, N);
    defer gpa.free(after);
    a.play();
    b.play();
    a.render(straight);
    b.render(paused[0..N]); // the first half, playing
    try t.expectEqualSlices(f32, straight[0..N], paused[0..N]);
    const pos0 = b.position();
    b.pause();
    b.render(paused); // silence
    for (paused) |v| try t.expectEqual(@as(f32, 0), v);
    const pos1 = b.position();
    try t.expect(pos1.paused);
    try t.expectEqual(pos0.row, pos1.row);
    try t.expectEqual(pos0.frames + N / 2, pos1.frames); // the output clock alone moved
    b.unpause();
    b.render(after);
    try t.expectEqualSlices(f32, straight[N..], after); // mid-flight, byte for byte
}

test "host: the loop law — once ends on the pass, times(1) on the second, a live switch on the next repeat" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const once = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 }); // the default: .once
    defer once.destroy();
    once.start();
    try t.expectEqual(PASS_FRAMES, renderUntilEnded(once, 10 * PASS_FRAMES));
    try t.expect(once.position().ended);
    const twice = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .{ .times = 1 } });
    defer twice.destroy();
    twice.start();
    try t.expectEqual(2 * PASS_FRAMES, renderUntilEnded(twice, 10 * PASS_FRAMES));
    // forever: no end inside three passes, then the switch — the map
    // starts counting at the switch, so the song ends when the row it
    // switched on comes round again
    const live = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer live.destroy();
    live.start();
    // 1440 divides a row (5760) and a pass, so the switch below lands
    // EXACTLY on row 2's boundary — the tick that belongs to the next
    // render call, which takes the loop word first
    var buf: [1440 * 2]f32 = undefined;
    var done: u64 = 0;
    while (done < 3 * PASS_FRAMES) : (done += 1440) live.render(&buf);
    try t.expect(!live.ended());
    while (done < 3 * PASS_FRAMES + 2 * ROW_FRAMES) : (done += 1440) live.render(&buf);
    live.setLoop(.once);
    try t.expectEqual(4 * PASS_FRAMES + 2 * ROW_FRAMES, renderUntilEnded(live, 10 * PASS_FRAMES));
    // ... and a restart re-arms the granted passes
    twice.play();
    try t.expectEqual(2 * PASS_FRAMES, renderUntilEnded(twice, 10 * PASS_FRAMES));
}

test "host: XXIII.c — a stop empties the mixer, and the next span is dead silence" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    // a delay at 95 % feedback on the two beeping channels: the tail
    // this letter is about, in a song with nothing else that rings
    doc.room.fx.delay.on = true;
    doc.room.fx.delay.fdbk = 95;
    doc.room.chan_send[0] = @splat(0);
    doc.room.chan_send[0][@intFromEnum(fxm.Unit.delay)] = 100;
    doc.room.chan_send[1] = doc.room.chan_send[0];
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer eng.destroy();
    eng.play();
    var buf: [4096 * 2]f32 = undefined;
    var i: usize = 0;
    while (i < 12) : (i += 1) eng.render(&buf); // ~1 s of song
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01); // it is sounding
    // ... and the delay line is holding a second of echo
    const line = &eng.fx.?.delay.buf;
    var held: f32 = 0;
    for (line) |*side| for (side) |v| {
        held = @max(held, @abs(v));
    };
    try t.expect(held > 0.01);
    // THE STOP: the transport goes, and so does everything the mixer
    // was holding — one span, no tail
    eng.stop();
    eng.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
    held = 0;
    for (line) |*side| for (side) |v| {
        held = @max(held, @abs(v));
    };
    try t.expectEqual(@as(f32, 0), held);
    // the room is not forgotten with the tail: the same play sounds again
    eng.play();
    i = 0;
    while (i < 12) : (i += 1) eng.render(&buf);
    peak = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01);
    // ... and `rewind` flushes it too
    eng.rewind();
    eng.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
}

test "host: setMute/setSolo by target recompose the four masks" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    doc.rig.chips[0].model = .mos8580;
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer eng.destroy();
    const p = eng.player.?;
    eng.setMute(.{ .channel = 3 }, true);
    try t.expect(p.glance_mute.load(.monotonic) & (1 << 3) != 0);
    try t.expect(p.glance_mute.load(.monotonic) & (1 << 2) == 0);
    eng.setMute(.{ .channel = 3 }, false);
    try t.expectEqual(@as(u64, 0), p.glance_mute.load(.monotonic));
    eng.setMute(.{ .voice = 1 }, true); // chip 0, voice 2
    try t.expectEqual(@as(u16, 0b010), eng.sid.gate_mask.load(.acquire));
    eng.setMute(.{ .voice = 1 }, false);
    eng.setMute(.{ .dust = 2 }, true); // no rack: nothing to store into, no crash
    eng.setSolo(.{ .chip = 0 }, true);
    try t.expectEqual(@as(u16, 0xFF8), eng.sid.gate_mask.load(.acquire));
    try t.expect(p.glance_mute.load(.monotonic) & 1 != 0);
    eng.setSolo(.{ .chip = 0 }, false);
    try t.expectEqual(@as(u16, 0), eng.sid.gate_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), p.glance_mute.load(.monotonic));
    // an out-of-range target is ignored, never a panic
    eng.setMute(.{ .chip = 9 }, true);
    eng.setSolo(.{ .fx = 7 }, true);
    try t.expectEqual(@as(u4, 0), eng.glances.fx_solo);
}

/// Which family sounds in the chunk-law song below.
const ChunkFamily = enum { sw, sw_tight, dust, dust_notes, dusk, pcm };

/// A one-family song — SW: the default instrument on chip 0's first
/// column with the beeps beside it; DUST: D01 on SYN1 (a reSID of its
/// own); DUSK: K01 on DUSK1 (software, the built-in morph table) —
/// rendered in one 16384-frame call and in `chunk`-frame calls: the
/// diff/signal RMS ratio (0 = identical).
fn chunkRatio(gpa: std.mem.Allocator, family: ChunkFamily, chunk: usize) !f64 {
    const doc = try familySong(gpa, family);
    defer doc.destroy();
    const big = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer big.destroy();
    const small = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer small.destroy();
    if (family == .sw or family == .sw_tight) try t.expect(big.hybridOn());
    big.start();
    small.start();
    const a = try gpa.alloc(f32, 4096 * 4 * 2);
    defer gpa.free(a);
    const b = try gpa.alloc(f32, 4096 * 4 * 2);
    defer gpa.free(b);
    big.render(a);
    var off: usize = 0;
    while (off < b.len) : (off += chunk * 2) small.render(b[off..@min(off + chunk * 2, b.len)]);
    var e2: f64 = 0;
    var s2: f64 = 0;
    for (a, b) |x, y| {
        e2 += @as(f64, x - y) * @as(f64, x - y);
        s2 += @as(f64, x) * @as(f64, x);
    }
    try t.expect(s2 > 0); // the family sounds
    return @sqrt(e2 / s2);
}

/// The chunk-law song for one family (the test's own document, built
/// over `testSong`'s two beeps).
fn familySong(gpa: std.mem.Allocator, family: ChunkFamily) !*song_mod.Song {
    const doc = try testSong(gpa);
    errdefer doc.destroy();
    const m = doc.module.?;
    switch (family) {
        .sw => {
            doc.rig.chips[0].model = .mos8580;
            doc.swi_pool.insts[0] = swinst.defaultInstrument();
            m.patterns[0].cells[0 * itf.MAX_CHANNELS + 52] = .{ .note = 49, .ins = 1 };
            m.patterns[0].cells[8 * itf.MAX_CHANNELS + 53] = .{ .note = 61, .ins = 1 };
        },
        .sw_tight => {
            // XXXV.3b: a start a tick before its row and one inside it
            m.speed = 3;
            doc.rig.chips[0].model = .mos8580;
            doc.rig.timing = .tight;
            doc.swi_pool.insts[0] = swinst.defaultInstrument();
            for (0..5) |row| m.patterns[0].cells[row * itf.MAX_CHANNELS + 52 + row % 2] = .{ .note = 49, .ins = 1 };
            m.patterns[0].cells[3 * itf.MAX_CHANNELS + 54] = .{ .note = 61, .ins = 1, .fx = 19, .fxparam = 0xD2 };
        },
        .dust => {
            doc.rig.dust[0] = .{ .on = true, .patch = 0 };
            m.patterns[0].cells[0 * itf.MAX_CHANNELS + sidrig.DUST_BASE] = .{ .note = 49, .ins = 1 };
            m.patterns[0].cells[8 * itf.MAX_CHANNELS + sidrig.DUST_BASE] = .{ .note = 61, .ins = 1 };
        },
        .dust_notes => {
            // XXXV.1: eight notes, two rows a tick pair apart, over a wrap
            // (D01, sustain and release F, its restart peeked) and over
            // SRC ENV A (D02, FM on RETRIG NOTE, strummed), both ways round
            m.speed = 2;
            doc.rig.dust[0] = .{ .on = true, .patch = 0 };
            doc.dust_bank[0].adsr = @splat(0x00FF);
            doc.dust_bank[0].hard_restart = .soft;
            const p = &doc.dust_bank[1];
            p.amp_src = .env_a;
            p.strum_ms = 7;
            p.fm.setOn(true);
            for ([_]u8{ 1, 1, 2, 2, 1, 2, 2, 1 }, 0..) |ins, row|
                m.patterns[0].cells[row * itf.MAX_CHANNELS + sidrig.DUST_BASE] = .{ .note = 49, .ins = ins };
        },
        .dusk => {
            doc.rig.dusk[0] = .{ .on = true, .patch = 0 };
            m.patterns[0].cells[0 * itf.MAX_CHANNELS + sidrig.DUSK_BASE] = .{ .note = 49, .ins = 1 };
            m.patterns[0].cells[8 * itf.MAX_CHANNELS + sidrig.DUSK_BASE] = .{ .note = 61, .ins = 1 };
        },
        .pcm => {
            // THE DECLICK (s160): every ramp shape inside 16384 frames
            // (rows 0-2 at speed 6) — the notes' rise, a `D04` slide's
            // tick-long ramps, a `Q02` retrigger's crossfade, a `^^^`
            // tail, a note-on-note crossfade at v32 — so a ramp in
            // flight crosses the host's buffer edges at every size
            m.patterns[0].cells[1 * itf.MAX_CHANNELS + 0] = .{ .fx = 4, .fxparam = 0x04 }; // D04
            m.patterns[0].cells[1 * itf.MAX_CHANNELS + 1] = .{ .fx = 17, .fxparam = 0x02 }; // Q02
            m.patterns[0].cells[2 * itf.MAX_CHANNELS + 0] = .{ .note = itf.NOTE_CUT };
            m.patterns[0].cells[2 * itf.MAX_CHANNELS + 1] = .{ .note = 57, .ins = 1, .volcmd = .vol, .volparam = 32 };
        },
    }
    return doc;
}

/// The six buffer sizes every family is pinned at: the tick at 6/125,
/// two ticks, three host sizes that never fall on a tick, and
/// --render's own 4096 — each against one 16384-frame call.
const CHUNK_SIZES = [_]usize{ 960, 1920, 100, 480, 64, 4096 };

test "host: THE CHUNK LAW at a chip — exact at ANY buffer size (s135, THE CHIP CLOCK SLACK taken)" {
    // The bare chip and its rack were chunk-invariant already
    // (src/tests.zig's two pins — no write between the calls, nothing
    // to be late). Through the PLAYER the register writes land at the
    // span boundaries, and since s135 the chip STANDS on that boundary
    // at every call's end: `Sid.render` hands reSID a margin it never
    // consumes, so the "budget exhausted" road that clocked the chip
    // ahead by 8 and 16 cycles at the first two calls after a reset
    // (s131's measurement: RMS 0.061 at 100/480/64 frames, exact only
    // at a tick's 960/1920) is never taken. Identical to the bit.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .sw, chunk));
}

test "XXXV.3b: THE CHUNK LAW at a chip with TIGHT on" {
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .sw_tight, chunk));
}

test "host: THE CHUNK LAW at a DUST slot — the same chip, the same law (s135)" {
    // DUST's reSID renders through the same `Sid.render` (dustrack.zig),
    // and its spans are cut by its 1 kHz tables, not by the tick — so the
    // late boundaries used to be the first two table steps (dust-ab's
    // three moved pins, first diff at frame 96). Exact now.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dust, chunk));
}

test "XXXV.1: THE CHUNK LAW at a DUST slot whose notes are guarded and struck" {
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dust_notes, chunk));
}

test "host: THE CHUNK LAW at the IT side's own mixer — the declick's ramps and tails (s160)" {
    // The PCM voices' gain ramps (s160, THE DECLICK: 17 samples up, 46
    // down, a slide's ramp across the whole tick) and the tails a cut
    // or a retrigger leaves are STATE IN THE VOICE, armed once at the
    // tick head and walked a sample at a time — so a ramp that a buffer
    // edge cuts in two resumes exactly where it stopped. Before s160
    // the step was recomputed from the running gain at every mix call,
    // which a ramp crossing an edge could feel.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .pcm, chunk));
}

test "host: THE CHUNK LAW at a DUSK slot — software, and pinned so the claim covers every family" {
    // No chip under DUSK; its note engine, 1 kHz matrix and frame memory
    // are per-sample state. This pin is what lets docs/dev/libduet.md
    // say "every family" instead of inferring it.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dusk, chunk));
}

// ------------------------------------------- XXIX.B4 THE RACK IS OPTIONAL

/// The allocator an Engine is created over in the B4 pins: every
/// request's size in order, and one size it can REFUSE — the old
/// out-of-memory road on demand. Frees, resizes and remaps go straight
/// to the parent (the leak gate stays the parent's).
const CountingAlloc = struct {
    parent: std.mem.Allocator,
    sizes: [64]usize = undefined,
    n: usize = 0,
    bytes: usize = 0,
    /// Refuse every request of exactly this many bytes.
    refuse_len: ?usize = null,
    refused: usize = 0,

    fn allocator(self: *CountingAlloc) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAlloc = @ptrCast(@alignCast(ctx));
        if (self.refuse_len == len) {
            self.refused += 1;
            return null;
        }
        const p = self.parent.rawAlloc(len, a, ra) orelse return null;
        if (self.n < self.sizes.len) self.sizes[self.n] = len;
        self.n += 1;
        self.bytes += len;
        return p;
    }

    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAlloc = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(m, a, new_len, ra);
    }

    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAlloc = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(m, a, new_len, ra);
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CountingAlloc = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(m, a, ra);
    }

    fn recorded(self: *const CountingAlloc) []const usize {
        return self.sizes[0..@min(self.n, self.sizes.len)];
    }
};

/// A resolver over one corpus folder — the test reads the disk, the
/// library never does. Holds what it handed out until `deinit`: up to
/// EIGHT files, a safe over-provision (the library asks a resolver for a
/// `.zon`'s `.it` and maybe its `.swm`, nothing else; its `.swi`
/// instruments are embedded), and a ninth fetch fails like a missing file.
const CorpusResolver = struct {
    gpa: std.mem.Allocator,
    dir: []const u8,
    held: [8]?[]u8 = @splat(null),

    fn fetch(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *CorpusResolver = @ptrCast(@alignCast(ctx));
        var pbuf: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ self.dir, name }) catch return null;
        for (&self.held) |*h| if (h.* == null) {
            h.* = std.fs.cwd().readFileAlloc(self.gpa, path, 16 << 20) catch return null;
            return h.*;
        };
        return null;
    }

    fn deinit(self: *CorpusResolver) void {
        for (self.held) |h| if (h) |b| self.gpa.free(b);
    }
};

/// A corpus `.zon` opened as the host does (`Song.open` + a resolver).
fn openCorpusZon(gpa: std.mem.Allocator, dir: []const u8, file: []const u8) !*song_mod.Song {
    var pbuf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, file });
    const zon = std.fs.cwd().readFileAlloc(gpa, path, 1 << 20) catch return error.SkipZigTest;
    defer gpa.free(zon);
    var r = CorpusResolver{ .gpa = gpa, .dir = dir };
    defer r.deinit();
    return song_mod.Song.open(gpa, zon, .zon, .{ .ctx = &r, .fetch = CorpusResolver.fetch }, null);
}

/// `frames` of a started Engine, asked for in `chunk`-frame calls.
fn renderFrames(gpa: std.mem.Allocator, eng: *Engine, frames: usize, chunk: usize) ![]f32 {
    const out = try gpa.alloc(f32, frames * 2);
    errdefer gpa.free(out);
    eng.start();
    var off: usize = 0;
    while (off < out.len) : (off += chunk * 2) eng.render(out[off..@min(off + chunk * 2, out.len)]);
    return out;
}

/// diff / signal, RMS (0 = the same samples).
fn rmsRatio(a: []const f32, b: []const f32) f64 {
    var e2: f64 = 0;
    var s2: f64 = 0;
    for (a, b) |x, y| {
        e2 += @as(f64, x - y) * @as(f64, x - y);
        s2 += @as(f64, x) * @as(f64, x);
    }
    return if (s2 == 0) 0 else @sqrt(e2 / s2);
}

/// `want` with the first entry equal to `size` taken out — the sequence
/// a request list has without that one request.
fn without(buf: []usize, want: []const usize, size: usize) []const usize {
    var n: usize = 0;
    var taken = false;
    for (want) |w| {
        if (!taken and w == size) {
            taken = true;
            continue;
        }
        buf[n] = w;
        n += 1;
    }
    return buf[0..n];
}

test "XXIX.B4: send_fx off makes exactly today's requests minus the rack, on every family; a rebuild reads the switch both ways" {
    const gpa = t.allocator;
    const RACK = @sizeOf(fxm.FxRack);
    // the IT song by type: the Engine, the song-end map, the player —
    // and the rack, with the switch on only
    {
        const doc = try testSong(gpa);
        defer doc.destroy();
        var on_a = CountingAlloc{ .parent = gpa };
        const on = try Engine.create(on_a.allocator(), doc, .{}, .{ .sample_rate = 48000 });
        defer on.destroy();
        var off_a = CountingAlloc{ .parent = gpa };
        const off = try Engine.create(off_a.allocator(), doc, .{}, .{ .sample_rate = 48000, .send_fx = false });
        defer off.destroy();
        try t.expect(on.fx != null and off.fx == null);
        try t.expect(off.player.?.fx == null); // the player was never wired to one
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player), RACK }, on_a.recorded());
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player) }, off_a.recorded());
        try t.expectEqual(on_a.bytes - RACK, off_a.bytes);
        // a REBUILD (the structural verbs' road) asks for the new player
        // and nothing else — the switch is read at every build
        try off.rebuild();
        try t.expect(off.fx == null);
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player), @sizeOf(pl.Player) }, off_a.recorded());
    }
    // THE SWITCH IS HONEST BOTH WAYS: `opts` is a public field and
    // `rebuild` a public verb, so a host can flip it on a live Engine.
    // Off: the rack is FREED (the leak gate would see a rack the Engine
    // forgot) and the render is the rack-less Engine's to the sample.
    // On again: a rack, and the sends sound.
    {
        const doc = try openCorpusZon(gpa, "tests/corpus", "sends.zon");
        defer doc.destroy();
        const FRAMES = 4096 * 4;
        const off = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .send_fx = false });
        defer off.destroy();
        const dry = try renderFrames(gpa, off, FRAMES, 4096);
        defer gpa.free(dry);

        const flip = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
        defer flip.destroy();
        try t.expect(flip.fx != null);
        flip.opts.send_fx = false;
        try flip.rebuild();
        try t.expect(flip.fx == null);
        try t.expect(flip.player.?.fx == null);
        const flipped_off = try renderFrames(gpa, flip, FRAMES, 4096);
        defer gpa.free(flipped_off);
        try t.expectEqualSlices(f32, dry, flipped_off);

        flip.stop();
        flip.opts.send_fx = true;
        try flip.rebuild();
        try t.expect(flip.fx != null);
        try t.expect(flip.player.?.fx.? == flip.fx.?);
        const flipped_on = try renderFrames(gpa, flip, FRAMES, 4096);
        defer gpa.free(flipped_on);
        try t.expect(rmsRatio(flipped_on, dry) > 0.01); // the sends sound again
    }
    // every family (a chip, a DUST slot, a DUSK slot, the PCM side): the
    // same requests in the same order, the rack's one taken out
    inline for (.{ ChunkFamily.sw, ChunkFamily.dust, ChunkFamily.dusk, ChunkFamily.pcm }) |family| {
        const doc = try familySong(gpa, family);
        defer doc.destroy();
        var on_a = CountingAlloc{ .parent = gpa };
        const on = try Engine.create(on_a.allocator(), doc, .{}, .{ .sample_rate = 48000 });
        defer on.destroy();
        var off_a = CountingAlloc{ .parent = gpa };
        const off = try Engine.create(off_a.allocator(), doc, .{}, .{ .sample_rate = 48000, .send_fx = false });
        defer off.destroy();
        try t.expect(on_a.n <= on_a.sizes.len);
        var buf: [64]usize = undefined;
        try t.expectEqualSlices(usize, without(&buf, on_a.recorded(), RACK), off_a.recorded());
        try t.expectEqual(on_a.n - 1, off_a.n);
        try t.expectEqual(on_a.bytes - RACK, off_a.bytes);
    }
}

test "XXIX.B4: a room with no send renders the same bytes with the rack and without — every family, any buffer size" {
    // The M32 TRANSPARENCY PIN, made a law of the switch: over a room
    // that arms no unit the rack is byte-transparent, so taking it away
    // moves nothing. Each family against today's Engine in one call,
    // at the chunk law's six sizes (and POCKET's 128-frame block).
    const gpa = t.allocator;
    const sizes = CHUNK_SIZES ++ [_]usize{128};
    inline for (.{ ChunkFamily.sw, ChunkFamily.dust, ChunkFamily.dusk, ChunkFamily.pcm }) |family| {
        const doc = try familySong(gpa, family);
        defer doc.destroy();
        const on = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
        defer on.destroy();
        const want = try renderFrames(gpa, on, 4096 * 4, 4096 * 4);
        defer gpa.free(want);
        var s2: f64 = 0;
        for (want) |x| s2 += @as(f64, x) * @as(f64, x);
        try t.expect(s2 > 0); // the family sounds
        for (sizes) |chunk| {
            const off = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .send_fx = false });
            defer off.destroy();
            try t.expect(off.fx == null);
            const got = try renderFrames(gpa, off, 4096 * 4, chunk);
            defer gpa.free(got);
            try t.expectEqualSlices(f32, want, got);
        }
    }
}

test "XXIX.B4: a song WITH sends plays its dry mix with the switch off — the old out-of-memory road, to the sample" {
    // Three corpus projects that SEND: sends.zon (the grid's `b64` into
    // an armed reverb, M33 — the PCM road), hybrid/sending-demo.zon
    // (chip 1 poured into a reverb — the SID engine's sending path) and
    // dusk/dusk-strips.zon (DUSK2 sent 30 into the delay — the synth
    // racks' road, its only send). No corpus project dials a DUST send;
    // DUST's strip taps the same way DUSK's does (`tap_on = taps.any
    // and …`, dustrack.zig).
    // Three Engines each, and the two references are established
    // without the switch: (1) today's Engine whose allocator REFUSES a
    // request of the rack's size — the out-of-memory road the build has
    // always tolerated; (2) today's Engine, rack and all, over the same
    // project with its four units switched off. The switch-off Engine
    // must equal both, at --render's 4096 and at POCKET's 128 — and must
    // NOT equal today's sending Engine, or the files sent nothing.
    const gpa = t.allocator;
    const FRAMES = 48000; // one second: the sends are open from row 0
    const projects = [_][2][]const u8{
        .{ "tests/corpus", "sends.zon" },
        .{ "tests/corpus/hybrid", "sending-demo.zon" },
        .{ "tests/corpus/dusk", "dusk-strips.zon" },
    };
    for (projects) |pj| {
        const doc = try openCorpusZon(gpa, pj[0], pj[1]);
        defer doc.destroy();

        const on = try Engine.create(gpa, doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000 });
        defer on.destroy();
        const wet = try renderFrames(gpa, on, FRAMES, 4096);
        defer gpa.free(wet);

        // (1) the out-of-memory road: the rack's one request refused
        var oom_a = CountingAlloc{ .parent = gpa, .refuse_len = @sizeOf(fxm.FxRack) };
        const oom = try Engine.create(oom_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000 });
        defer oom.destroy();
        try t.expectEqual(@as(usize, 1), oom_a.refused);
        try t.expect(oom.fx == null);
        const oom_out = try renderFrames(gpa, oom, FRAMES, 4096);
        defer gpa.free(oom_out);

        // (2) the rack over the same project with every unit off
        const dry_doc = try openCorpusZon(gpa, pj[0], pj[1]);
        defer dry_doc.destroy();
        dry_doc.room.fx.delay.on = false;
        dry_doc.room.fx.reverb.on = false;
        dry_doc.room.fx.chorus.on = false;
        dry_doc.room.fx.drive.on = false;
        const unarmed = try Engine.create(gpa, dry_doc, .{ .sid_mute = dry_doc.sid_mute }, .{ .sample_rate = 48000 });
        defer unarmed.destroy();
        try t.expect(unarmed.fx != null);
        const unarmed_out = try renderFrames(gpa, unarmed, FRAMES, 4096);
        defer gpa.free(unarmed_out);
        try t.expectEqualSlices(f32, oom_out, unarmed_out); // the two references agree

        // the switch, at two host block sizes
        for ([_]usize{ 4096, 128 }) |chunk| {
            var off_a = CountingAlloc{ .parent = gpa, .refuse_len = @sizeOf(fxm.FxRack) };
            const off = try Engine.create(off_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000, .send_fx = false });
            defer off.destroy();
            try t.expectEqual(@as(usize, 0), off_a.refused); // it never asked
            const dry = try renderFrames(gpa, off, FRAMES, chunk);
            defer gpa.free(dry);
            try t.expectEqualSlices(f32, oom_out, dry);
        }
        // ... and the sends were real: today's Engine is not the dry mix
        try t.expect(rmsRatio(wet, oom_out) > 0.01);
    }
}

test "XXIX.B4: the verbs on an Engine with no rack — mute, solo, stop, rewind, duration" {
    const gpa = t.allocator;
    const doc = try openCorpusZon(gpa, "tests/corpus", "sends.zon");
    defer doc.destroy();
    const FRAMES = 4096 * 4;
    const opts: Opts = .{ .sample_rate = 48000, .loop = .forever, .send_fx = false };
    const plain_eng = try Engine.create(gpa, doc, .{}, opts);
    defer plain_eng.destroy();
    const plain = try renderFrames(gpa, plain_eng, FRAMES, 4096);
    defer gpa.free(plain);
    var peak: f32 = 0;
    for (plain) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01);

    // A RETURN STRIP THAT DOES NOT EXIST: its mute and its solo land in
    // the glances (a host reads back what it set) and nothing hears
    // them — the dry mix plays on, exactly as it does on today's
    // Engine over a room that arms no unit (the rack's solo drops the
    // dry only while a unit is live). Every unit, both verbs, and an
    // out-of-range unit ignored as ever.
    const off = try Engine.create(gpa, doc, .{}, opts);
    defer off.destroy();
    for (0..fxm.N_UNITS) |u| {
        off.setMute(.{ .fx = @intCast(u) }, true);
        off.setSolo(.{ .fx = @intCast(u) }, true);
    }
    off.setSolo(.{ .fx = 7 }, true);
    try t.expectEqual(@as(u4, 0xF), off.glances.fx_mute);
    try t.expectEqual(@as(u4, 0xF), off.glances.fx_solo);
    const soloed = try renderFrames(gpa, off, FRAMES, 4096);
    defer gpa.free(soloed);
    try t.expectEqualSlices(f32, plain, soloed);
    {
        const dry_doc = try openCorpusZon(gpa, "tests/corpus", "sends.zon");
        defer dry_doc.destroy();
        dry_doc.room.fx.reverb.on = false; // the project's one unit
        const unarmed = try Engine.create(gpa, dry_doc, off.glances, .{ .sample_rate = 48000, .loop = .forever });
        defer unarmed.destroy();
        try t.expect(unarmed.fx != null);
        try t.expectEqual(@as(u32, 0xF), unarmed.fx.?.solo.load(.monotonic));
        const want = try renderFrames(gpa, unarmed, FRAMES, 4096);
        defer gpa.free(want);
        try t.expectEqualSlices(f32, want, soloed);
    }
    off.setGlances(.{});

    // THE MIXER FLUSH with no rack to flush: stop and rewind are dead
    // silence at the next span, play sounds again, pause holds
    var buf: [4096 * 2]f32 = undefined;
    off.stop();
    off.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
    off.play();
    off.render(&buf);
    peak = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01);
    off.rewind();
    off.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
    off.playOn();
    off.pause();
    off.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
    off.unpause();
    off.render(&buf);
    peak = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01);

    // THE LENGTH: the dry run asks for no rack (since XXIX.B5 it never
    // does, whatever the host's switch), and the answer is today's (a
    // length never depends on the sends)
    {
        const song = try testSong(gpa);
        defer song.destroy();
        const on = try Engine.create(gpa, song, .{}, .{ .sample_rate = 48000 });
        defer on.destroy();
        var off_a = CountingAlloc{ .parent = gpa };
        const short = try Engine.create(off_a.allocator(), song, .{}, .{ .sample_rate = 48000, .send_fx = false });
        defer short.destroy();
        const before = off_a.n;
        const len = try short.duration(10 * PASS_FRAMES);
        try t.expectEqual(try on.duration(10 * PASS_FRAMES), len);
        try t.expectEqual(PASS_FRAMES, len);
        try t.expectEqual(before + 3, off_a.n); // the dry run's Engine, map and player, here ...
        for (off_a.recorded()) |n| try t.expect(n != @sizeOf(fxm.FxRack)); // ... and no rack
    }
}

// ------------------------------------------- XXIX.B5 THE SMALL ENGINE

test "XXIX.B5: every span buffer and every ring is the size its compile-time knob says, and a long block is sliced at the FX bus" {
    // src/options.zig's four sizes reach every buffer they govern — so a
    // build that chooses them (DUET POCKET's) gets them everywhere, and
    // the default build is today's (options.zig's own test pins those).
    const o = @import("options.zig");
    const span = o.span_frames;
    const len = struct {
        fn of(comptime T: type, comptime field: []const u8) usize {
            return @typeInfo(@FieldType(T, field)).array.len;
        }
    }.of;
    try t.expectEqual(span, dsp.SPAN_FRAMES);
    // the FX bus, and the Engine's slice: twice the span (today's 8,192)
    try t.expectEqual(2 * span, fxm.FX_SPAN);
    // the IT player's scratch
    try t.expectEqual(span * 2, len(pl.Player, "sum_buf"));
    try t.expectEqual(span * 2, len(pl.Player, "eq_scratch"));
    // the chips (inside the Engine, by value), DUST's and DUSK's racks
    try t.expectEqual(span, len(sid_eng.SidEngine, "tmp"));
    try t.expectEqual(span, len(sid_eng.SidEngine, "ftmp"));
    try t.expectEqual(span * 2, len(sid_eng.SidEngine, "stmp"));
    try t.expectEqual(span, len(dustrack.DustRack, "tmp"));
    try t.expectEqual(span, len(dustrack.DustRack, "ftmp"));
    try t.expectEqual(span * 2, len(dustrack.DustRack, "stmp"));
    try t.expectEqual(span * 2, len(duskrack.DuskRack, "stmp"));
    try t.expectEqual(span, len(duskrack.DuskRack, "scratch"));
    try t.expectEqual(span, len(duskrack.DuskRack, "scratch_r"));
    // the FX rack's buses and its ducker's scratch
    try t.expectEqual(fxm.FX_SPAN * 2, @typeInfo(@typeInfo(@FieldType(fxm.FxRack, "bus")).array.child).array.len);
    try t.expectEqual(fxm.FX_SPAN, len(fxm.FxRack, "duck_scratch"));
    // the three capacities
    try t.expectEqual(o.tap_ring_frames * 2, len(tapm.Tap, "buf"));
    try t.expectEqual(o.event_ring_cap, len(events.Ring, "buf"));
    try t.expectEqual(o.song_end_table_len, len(pl.VisitedMap, "table"));

    // A HOST BLOCK BIGGER THAN THE FX BUS IS SLICED AT IT: the armed
    // rack holds the frames of the last span it began, so a block of
    // three buses and 17 frames leaves it at 17 — and the samples are the
    // ones the same frames rendered in 17-frame calls make (THE CHUNK
    // LAW's pin, on a project it holds for)
    const gpa = t.allocator;
    const doc = try openCorpusZon(gpa, "tests/corpus", "sends.zon");
    defer doc.destroy();
    const frames = fxm.FX_SPAN * 3 + 17;
    const big = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer big.destroy();
    const one = try renderFrames(gpa, big, frames, frames);
    defer gpa.free(one);
    try t.expect(big.fx.?.live[@intFromEnum(fxm.Unit.reverb)]); // the project's one unit, armed
    try t.expectEqual(@as(usize, 17), big.fx.?.span);
    const small = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer small.destroy();
    const many = try renderFrames(gpa, small, frames, 17);
    defer gpa.free(many);
    try t.expectEqualSlices(f32, one, many);
}

/// `duration`'s dry run as it stood before XXIX.B5, over an Engine with
/// the send-FX rack (the reference the new one must equal).
fn dryRunWithRack(gpa: std.mem.Allocator, song: *const song_mod.Song, sid_mute: u16, rate: u32, cap_frames: u64) !u64 {
    const dry = try Engine.create(gpa, song, .{ .sid_mute = sid_mute }, .{ .sample_rate = rate, .loop = .once, .jam = false, .send_fx = true });
    defer dry.destroy();
    try t.expect(dry.fx != null);
    dry.start();
    var buf: [1024 * 2]f32 = undefined;
    var done: u64 = 0;
    while (!dry.ended() and done < cap_frames) : (done += 1024) dry.render(&buf);
    if (!dry.ended()) return cap_frames;
    if (dry.player != null) return dry.framesMixed();
    return dry.frames.load(.monotonic);
}

test "XXIX.B5: duration()'s dry run never builds the rack, and measures what a dry run with the rack measures" {
    // m64's word: the rack shapes the sound, never the length. So the
    // private dry run is rack-less WHATEVER the host's `send_fx` — B4
    // made it inherit the switch, which still built 1.2 MB for every
    // `duration` a desktop host asked. The pin, per song: a host Engine
    // WITH a rack makes the rack-less requests for its dry run, and the
    // answer is the old dry run's (with a rack, armed where the song
    // arms one) and the rack-less host's, to the frame. The songs: the
    // two-beep IT song that ends after one pass (the B4 test's), the
    // three corpus projects that SEND (PCM, chip, DUSK: a rack that is
    // live in the old dry run), and a standalone SID-Wizard module (no
    // map: its own end).
    const gpa = t.allocator;
    const CAP: u64 = 20 * 48000;
    const Case = struct { doc: *song_mod.Song, cap: u64, ends: bool };
    var cases: [5]Case = undefined;
    cases[0] = .{ .doc = try testSong(gpa), .cap = 10 * PASS_FRAMES, .ends = true };
    defer cases[0].doc.destroy();
    cases[1] = .{ .doc = try openCorpusZon(gpa, "tests/corpus", "sends.zon"), .cap = CAP, .ends = true };
    defer cases[1].doc.destroy();
    cases[2] = .{ .doc = try openCorpusZon(gpa, "tests/corpus/hybrid", "sending-demo.zon"), .cap = CAP, .ends = true };
    defer cases[2].doc.destroy();
    cases[3] = .{ .doc = try openCorpusZon(gpa, "tests/corpus/dusk", "dusk-strips.zon"), .cap = CAP, .ends = true };
    defer cases[3].doc.destroy();
    {
        const swm = std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20) catch return error.SkipZigTest;
        defer gpa.free(swm);
        cases[4] = .{ .doc = try song_mod.Song.openSwm(gpa, swm), .cap = CAP, .ends = false };
    }
    defer cases[4].doc.destroy();
    var rack_live_somewhere = false;
    for (cases) |cs| {
        const doc = cs.doc;
        var on_a = CountingAlloc{ .parent = gpa };
        const on = try Engine.create(on_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000 });
        defer on.destroy();
        try t.expect(on.fx != null); // the host keeps its rack ...
        var off_a = CountingAlloc{ .parent = gpa };
        const off = try Engine.create(off_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000, .send_fx = false });
        defer off.destroy();

        const on_before = on_a.n;
        const len = try on.duration(cs.cap);
        // ... and its dry run asked for exactly what a rack-less Engine
        // asks for — the same requests in the same order, no rack
        try t.expect(on_a.n <= on_a.sizes.len);
        try t.expectEqualSlices(usize, off_a.recorded(), on_a.recorded()[on_before..]);
        for (on_a.recorded()[on_before..]) |n| try t.expect(n != @sizeOf(fxm.FxRack));
        // the length is the old dry run's, rack and all, and the
        // rack-less host's
        try t.expectEqual(try dryRunWithRack(gpa, doc, doc.sid_mute, 48000, cs.cap), len);
        try t.expectEqual(try off.duration(cs.cap), len);
        if (cs.ends) try t.expect(len < cs.cap); // a real end, not the cap
        if (doc.room.fx.delay.on or doc.room.fx.reverb.on or doc.room.fx.chorus.on or doc.room.fx.drive.on)
            rack_live_somewhere = true;
    }
    try t.expect(rack_live_somewhere); // the old dry run's rack was armed, so it could have mattered
}

// ------------------------------------------------- XXI.d THE EVENT RING's pins

/// Drain an Engine's ring into a list (the host's own loop).
fn drainEvents(gpa: std.mem.Allocator, eng: *Engine) ![]events.Event {
    var list: std.ArrayList(events.Event) = .{};
    errdefer list.deinit(gpa);
    while (eng.events.pop()) |ev| try list.append(gpa, ev);
    return list.toOwnedSlice(gpa);
}

test "ring: rows land on the tick grid, notes/effects/volcol/markers carry their bytes, the loop and the end speak" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const m = doc.module.?;
    m.patterns[0].cells[4 * itf.MAX_CHANNELS + 0] = .{ .fx = 19, .fxparam = 0x30 }; // S30: inert, an effect byte
    m.patterns[0].cells[8 * itf.MAX_CHANNELS + 1] = .{ .volcmd = .vol, .volparam = 32 };
    m.patterns[0].cells[12 * itf.MAX_CHANNELS + 0] = .{ .note = itf.NOTE_OFF };
    try t.expect(doc.setMarker(.{ .pattern = 0, .row = 16, .chan = 3, .value = 0x1234 }));
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .{ .times = 1 } });
    defer eng.destroy();
    eng.start();
    _ = renderUntilEnded(eng, 10 * PASS_FRAMES);
    const evs = try drainEvents(gpa, eng);
    defer gpa.free(evs);
    try t.expectEqual(@as(u32, 0), eng.events.takeDropped());
    // every row of the two passes, at k * ROW_FRAMES exactly, in order
    var rows: usize = 0;
    var saw_order = false;
    var saw_note0 = false;
    var saw_note1 = false;
    var saw_fx = false;
    var saw_vol = false;
    var saw_off = false;
    var saw_marker = false;
    var saw_loop = false;
    var saw_end = false;
    for (evs) |ev| switch (ev.kind) {
        .row => {
            try t.expectEqual(rows * ROW_FRAMES, ev.frame);
            try t.expectEqual(@as(u16, @intCast(rows % 64)), ev.row);
            try t.expectEqual(@as(u16, 0), ev.pattern);
            try t.expectEqual(@as(u8, 0), ev.tick);
            rows += 1;
        },
        .order => {
            try t.expectEqual(@as(u64, 0), ev.frame);
            saw_order = true;
        },
        .note_on => {
            try t.expectEqual(events.Dialect.it, ev.dialect);
            if (ev.frame == 0 and ev.channel == 0) {
                try t.expectEqual(@as(u8, 61), ev.a);
                try t.expectEqual(@as(u8, 1), ev.b);
                saw_note0 = true;
            }
            if (ev.frame == 0 and ev.channel == 1) saw_note1 = true;
        },
        .note_off => if (ev.frame == 12 * ROW_FRAMES and ev.channel == 0) {
            try t.expectEqual(itf.NOTE_OFF, ev.a);
            saw_off = true;
        },
        .effect => if (ev.frame == 4 * ROW_FRAMES) {
            try t.expectEqual(@as(u8, 0), ev.channel);
            try t.expectEqual(@as(u8, 19), ev.a);
            try t.expectEqual(@as(u8, 0x30), ev.b);
            try t.expectEqual(@as(u16, 4), ev.row);
            saw_fx = true;
        },
        .volcol => if (ev.frame == 8 * ROW_FRAMES) {
            try t.expectEqual(@as(u8, 1), ev.channel);
            try t.expectEqual(@as(u8, 32), ev.b);
            saw_vol = true;
        },
        .marker => {
            try t.expectEqual(16 * ROW_FRAMES, ev.frame % PASS_FRAMES);
            try t.expectEqual(@as(u8, 3), ev.channel);
            try t.expectEqual(@as(u8, 0x34), ev.a);
            try t.expectEqual(@as(u8, 0x12), ev.b);
            try t.expectEqual(@as(u16, 16), ev.row);
            saw_marker = true;
        },
        .song_loop => {
            // .times(1): the list wraps at PASS (the granted pass) and
            // again at 2*PASS, a tick before the map ends the song
            try t.expectEqual(@as(u64, 0), ev.frame % PASS_FRAMES);
            try t.expect(ev.frame == PASS_FRAMES or ev.frame == 2 * PASS_FRAMES);
            saw_loop = true;
        },

        .song_end => {
            try t.expectEqual(2 * PASS_FRAMES, ev.frame);
            saw_end = true;
        },
        .pattern_loop => {},
    };
    try t.expectEqual(@as(usize, 128), rows); // two passes: .times(1)
    try t.expect(saw_order and saw_note0 and saw_note1 and saw_fx and saw_vol and saw_off and saw_marker and saw_loop and saw_end);
    // a stopped Engine (ended) emits nothing more
    var buf: [256 * 2]f32 = undefined;
    eng.render(&buf);
    try t.expect(eng.events.pop() == null);
}

test "XXXV.4: the first events after a play, a jump and a loop are stamped where they sound" {
    const gpa = std.testing.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .send_fx = false });
    defer eng.destroy();
    var buf: [480 * 2]f32 = undefined;
    for (0..3) |how| {
        for (0..7) |_| eng.render(&buf);
        while (eng.events.pop()) |_| {}
        const at = eng.frames.load(.monotonic);
        switch (how) {
            0 => eng.play(),
            1 => eng.playFrom(0, 4),
            else => eng.playPattern(0, 0),
        }
        eng.render(&buf);
        var rows: usize = 0;
        while (eng.events.pop()) |ev| {
            try t.expect(ev.frame >= at and ev.frame < at + 480);
            rows += @intFromBool(ev.kind == .row);
        }
        try t.expectEqual(@as(usize, 1), rows);
    }
}

test "ring: the stream is the same whatever the host's buffer size (§ 7.4)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    try t.expect(doc.setMarker(.{ .pattern = 0, .row = 3, .chan = 0, .value = 7 }));
    const big = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer big.destroy();
    const small = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer small.destroy();
    big.start();
    small.start();
    const a = try gpa.alloc(f32, 4096 * 2);
    defer gpa.free(a);
    var done: u64 = 0;
    while (done < 2 * PASS_FRAMES + 100) : (done += 4096) big.render(a);
    done = 0;
    while (done < 2 * PASS_FRAMES + 100) : (done += 64) small.render(a[0 .. 64 * 2]);
    const ea = try drainEvents(gpa, big);
    defer gpa.free(ea);
    const eb = try drainEvents(gpa, small);
    defer gpa.free(eb);
    try t.expect(ea.len > 130); // two passes of rows, the notes, the markers, a loop
    try t.expectEqual(ea.len, eb.len);
    for (ea, eb) |x, y| try t.expect(std.meta.eql(x, y));
}

const DuskTraceCatch = struct {
    frames: [8]u64 = @splat(0),
    n: usize = 0,
    fn hook(ctx: *anyopaque, tt: u64, slot: u8, ev: duskm.TraceEv) void {
        const self: *DuskTraceCatch = @ptrCast(@alignCast(ctx));
        _ = slot;
        if (ev.kind != .note) return;
        if (self.n < self.frames.len) self.frames[self.n] = tt;
        self.n += 1;
    }
};

test "ring: a DUSK note_on's frame is the trace road's own stamp (§ 7.4 — the two clocks agree)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    doc.rig.dusk[0].on = true; // K01, the built-in table (sample $00 needs no bank)
    const m = doc.module.?;
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + sidrig.DUSK_BASE] = .{ .note = 49, .ins = 1 };
    m.patterns[0].cells[6 * itf.MAX_CHANNELS + sidrig.DUSK_BASE] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[9 * itf.MAX_CHANNELS + sidrig.DUSK_BASE] = .{ .note = 56, .ins = 1, .fx = 19, .fxparam = 0xD2 }; // SD2: two ticks late
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer eng.destroy();
    const rack = eng.dusk orelse return error.NoDuskRack;
    var caught = DuskTraceCatch{};
    rack.slots[0].trace_fn = DuskTraceCatch.hook;
    rack.slots[0].trace_ctx = &caught;
    eng.start();
    const buf = try gpa.alloc(f32, 1000 * 2); // an odd size: the ticks fall inside the buffers
    defer gpa.free(buf);
    var done: u64 = 0;
    while (done < 12 * ROW_FRAMES) : (done += 1000) eng.render(buf);
    const evs = try drainEvents(gpa, eng);
    defer gpa.free(evs);
    var ring_frames: [8]u64 = undefined;
    var n: usize = 0;
    for (evs) |ev| {
        if (ev.kind == .note_on and ev.dialect == .dusk) {
            try t.expectEqual(@as(u8, sidrig.DUSK_BASE), ev.channel);
            if (n < 8) ring_frames[n] = ev.frame;
            n += 1;
        }
    }
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqual(@as(usize, 3), caught.n);
    try t.expectEqualSlices(u64, caught.frames[0..3], ring_frames[0..3]);
    try t.expectEqual(@as(u64, 0), ring_frames[0]);
    try t.expectEqual(6 * ROW_FRAMES, ring_frames[1]);
    try t.expectEqual(9 * ROW_FRAMES + 2 * 960, ring_frames[2]); // the delayed cell's own tick
    // ... and the delayed cell's event says which tick it dispatched on
    for (evs) |ev| if (ev.kind == .note_on and ev.dialect == .dusk and ev.row == 9)
        try t.expectEqual(@as(u8, 2), ev.tick);
}

test "host: duration() is the frame the transport ends on, whatever Engine asks (§ 7.4)" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const live = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .jam = true });
    defer live.destroy();
    try t.expectEqual(PASS_FRAMES, try live.duration(100 * PASS_FRAMES));
    // the cap when the song does not end inside it
    try t.expectEqual(@as(u64, 10 * ROW_FRAMES), try live.duration(10 * ROW_FRAMES));
    // the dry run left the live Engine where it was: nothing rendered
    try t.expectEqual(@as(u64, 0), live.frames.load(.monotonic));
    try t.expect(live.events.pop() == null);
}

test "stop: a SID-Wizard module's chips go silent on a player with NO jam lane (s136e, the web player's road)" {
    const gpa = t.allocator;
    const bytes = std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    const doc = try song_mod.Song.open(gpa, bytes, .swm, null, null);
    defer doc.destroy();
    // a PLAYER's engine: the keyboard never armed, so the 50 Hz jam lane
    // does not exist — the frame the stop's silence used to ride
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .jam = false });
    defer eng.destroy();
    try t.expect(!eng.sid.lanes[swrig.LANE_JAM].active);
    eng.start();
    const buf = try gpa.alloc(f32, 4096 * 2);
    defer gpa.free(buf);
    var loud: f32 = 0;
    for (0..24) |_| { // two seconds: voices sounding
        eng.render(buf);
        for (buf) |x| loud = @max(loud, @abs(x));
    }
    try t.expect(loud > 0.01);
    eng.stop();
    // the silence lands at the next render's head; the chip's filter
    // rings for a span at most — by the fourth chunk, nothing
    var quiet: f32 = 0;
    for (0..4) |_| {
        eng.render(buf);
        quiet = 0;
        for (buf) |x| quiet = @max(quiet, @abs(x));
    }
    try t.expect(quiet < 0.001);
}

test "ring: a standalone SWM's rows ride the rack's lane clock, chunk-independently" {
    const gpa = t.allocator;
    const bytes = std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20) catch return error.SkipZigTest;
    defer gpa.free(bytes);
    const doc = try song_mod.Song.open(gpa, bytes, .swm, null, null);
    defer doc.destroy();
    const big = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer big.destroy();
    const small = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer small.destroy();
    try t.expect(big.sw_player != null and big.player == null);
    big.start();
    small.start();
    const a = try gpa.alloc(f32, 4096 * 2);
    defer gpa.free(a);
    // the same TOTAL for both roads (an extra chunk is an extra lane
    // frame's rows); 128 does not divide the 480-frame lane
    const total: u64 = 4096 * 47;
    var done: u64 = 0;
    while (done < total) : (done += 4096) big.render(a);
    done = 0;
    while (done < total) : (done += 128) small.render(a[0 .. 128 * 2]);

    const ea = try drainEvents(gpa, big);
    defer gpa.free(ea);
    const eb = try drainEvents(gpa, small);
    defer gpa.free(eb);
    // the song lane runs at 50 Hz x fspeed (a multispeed tune calls the
    // player fspeed times a frame; the full tick is the LAST call)
    const call_frames: u64 = 48000 / (50 * @as(u64, doc.sw_module.?.header.fspeed));
    var rows: usize = 0;
    var last: u64 = 0;
    for (ea) |ev| {
        try t.expectEqual(events.Dialect.sw, ev.dialect);
        if (ev.kind == .row) {
            try t.expect(ev.frame >= last);
            try t.expectEqual(@as(u64, 0), ev.frame % call_frames);

            last = ev.frame;
            rows += 1;
        }
    }
    try t.expect(rows > 40); // three tracks, a few rows a second
    try t.expectEqual(ea.len, eb.len);
    for (ea, eb) |x, y| try t.expect(std.meta.eql(x, y));
}

// ---- XXXI THE WAV SHEET, through the real Engine ---------------------

const sheet_mod = @import("sheet.zig");

const SheetCollect = struct {
    data: std.ArrayList(f32) = .{},
    gpa: std.mem.Allocator,
    fn write(ctx: *anyopaque, s: []const f32) anyerror!void {
        const self: *SheetCollect = @ptrCast(@alignCast(ctx));
        try self.data.appendSlice(self.gpa, s);
    }
    fn sink(self: *SheetCollect) sheet_mod.Sink {
        return .{ .ctx = self, .write = write };
    }
};

fn sheetRun(gpa: std.mem.Allocator, doc: *const song_mod.Song, target: Jam, first: u8, notes: u8, out: *SheetCollect) !sheet_mod.Stats {
    const job = try sheet_mod.Job.create(gpa, .{
        .song = doc,
        .target = target,
        .first_sw = first,
        .notes = notes,
        .note_frames = 4410,
        .tail_frames = 8820,
        .sample_rate = 44100,
        .sink = out.sink(),
    });
    defer job.destroy();
    return job.runToEnd();
}

test "XXXI: a wav sheet's slice is the note played alone, equal slices, the tail rings and fades" {
    const gpa = t.allocator;
    const doc = try familySong(gpa, .dust);
    defer doc.destroy();
    const target: Jam = .{ .dust = .{ .slot = 0, .note = 0, .patch = 0 } };
    var all = SheetCollect{ .gpa = gpa };
    defer all.data.deinit(gpa);
    const st = try sheetRun(gpa, doc, target, 37, 3, &all); // C-4, C#4, D-4
    const slice: usize = 4410 + 8820;
    try t.expectEqual(@as(u32, 3), st.slices);
    try t.expectEqual(@as(u64, slice), st.slice_frames);
    try t.expectEqual(slice * 2 * 3, all.data.items.len);
    try t.expect(st.peak > 0.01);
    // EVERY SLICE IS THE NOTE ALONE: slice k == a one-note sheet at key k
    for (0..3) |k| {
        var one = SheetCollect{ .gpa = gpa };
        defer one.data.deinit(gpa);
        _ = try sheetRun(gpa, doc, target, @intCast(37 + k), 1, &one);
        try t.expectEqualSlices(f32, one.data.items, all.data.items[k * slice * 2 .. (k + 1) * slice * 2]);
    }
    // the TAIL rings past the note-off (the default patch's release) and
    // the fade lands the slice on silence
    const s0 = all.data.items[0 .. slice * 2];
    var after: f32 = 0;
    for (s0[4410 * 2 .. 6000 * 2]) |x| after = @max(after, @abs(x));
    try t.expect(after > 1e-4);
    try t.expect(@abs(s0[s0.len - 1]) < 1e-6 and @abs(s0[s0.len - 2]) < 1e-6);
    // ... and the notes differ: a semitone apart, not one note three times
    try t.expect(!std.mem.eql(f32, all.data.items[0..slice * 2], all.data.items[slice * 2 .. slice * 4]));
}

test "XXXI: every family sounds through the sheet's keyboard road" {
    const gpa = t.allocator;
    const cases = [_]struct { fam: ChunkFamily, target: Jam }{
        .{ .fam = .pcm, .target = .{ .pcm = .{ .note = 0, .ins = 1 } } },
        .{ .fam = .sw, .target = .{ .sw = .{ .note = 0, .ins = 0 } } },
        .{ .fam = .dust, .target = .{ .dust = .{ .slot = 0, .note = 0, .patch = 0 } } },
        .{ .fam = .dusk, .target = .{ .dusk = .{ .slot = 0, .note = 0, .patch = 0 } } },
    };
    for (cases) |c| {
        const doc = try familySong(gpa, c.fam);
        defer doc.destroy();
        var out = SheetCollect{ .gpa = gpa };
        defer out.data.deinit(gpa);
        const st = try sheetRun(gpa, doc, c.target, 37, 2, &out);
        try t.expectEqual(@as(u32, 2), st.slices);
        try t.expect(st.peak > 0.001);
    }
}
