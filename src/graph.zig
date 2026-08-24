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
//! taps — bound to a document it does NOT own: `Bind` is pointers into
//! whoever holds the song today (the Session live, a Job's own copies
//! offline; XXI.b's `Song` replaces both).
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
//! `setSolo` and `setScope` are STRUCTURAL: they require that `render`
//! is not running and will not run until they return — the tracker's
//! `audio.stop()`…`audio.start()` bracket is that guarantee, and a Job
//! is single-threaded by construction. `setGlances` and `start` are
//! VALUE verbs: atomics the render thread reads at its next span head,
//! safe beside a running `render`. An Engine is heap-pinned and never
//! moves — the players, the wires and the racks point INTO it.
//!
//! THE AUDIO CALLBACK LAW holds for `render`: no lock, no allocation,
//! no I/O. Everything that allocates lives in `build` (reSID's FIR
//! setup, DUSK's frame memory, the FX rack's megabyte).

const std = @import("std");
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

    pub fn call(ctx: *anyopaque) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        self.drainReset();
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
        if (self.sw.reset_request.swap(false, .acq_rel)) {
            self.sw.setSubtune(self.sw.subtune);
            // gate-offs on EVERY chip the module has: release tails ring
            // out (a co-played .sws left three voices sustaining)
            swplayer.silence(self.sw, self.engine);
            self.leadRoll();
        }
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
    fn leadRoll(self: *CoPlay) void {
        const n = 3 * @as(u32, self.sw.module.header.fspeed) - 1;
        var i: u32 = 0;
        while (i < n) : (i += 1) self.sw.callUngated(self.engine);
    }
};

pub fn wireCoPlay(p: *pl.Player, cp: *CoPlay, fspeed: u8) void {
    p.swm_call_fn = CoPlay.call;
    p.swm_call_ctx = cp;
    p.swm_fspeed = fspeed;
    p.sid_render_fn = CoPlay.render;
    p.sid_render_ctx = cp;
    cp.leadRoll(); // initial start is a "reset" too: align note-starts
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
/// it, openmpt's RowVisitor law, player.zig).
pub const Loop = enum { forever, once };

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
};

/// What the graph is bound to: POINTERS into whoever owns the document
/// (the Session live, the Job's own pinned copies offline — a Job never
/// moves, the Session never moves). Read at `build` time only, except
/// what the audio thread reads through them forever after: the module
/// (patterns, orders, the sample bank), the pool (the jam's voices hold
/// pointers into it — GOTCHAS), the room and its generation, the chord
/// table's slice (re-read every frame: the buffer never moves, a torn
/// length is one of two valid lengths), the two patch banks (THE STALE
/// JAM: never a copy). XXI.b's `Song` is this struct with an owner.
pub const Bind = struct {
    module: ?*itf.Module = null,
    swm: ?*swmod.SwModule = null,
    subtune: u8 = 0,
    /// The S## address space — every slot, blank ones included (the
    /// slot law: wiring an EMPTY pool costs nothing and every slot
    /// filled later is live the moment it is filled — s58).
    pool: []const swinst.SwInstrument = &.{},
    /// The chip inventory + channel map + DUST/DUSK slots + quality.
    /// "No SID at all" is `Rig.init()` — no chip has a model.
    rig: *const sidrig.Rig,
    /// The chip a SW module's chips are born as where the rig does not
    /// say (boot: CLI > .zon > 8580), and the keyboard's chip 0.
    sid_model: sid_eng.Model = .mos8580,
    room: *const dsp.Room,
    room_gen: *const std.atomic.Value(u32),
    chords: *const []u8,
    chord_bases: *const [swmod.MAX_CHORDS]u8,
    dust_bank: *const [dustm.PATCHES]dustm.Patch,
    dusk_bank: *const [duskm.PATCHES]duskm.Patch,
};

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

    fn soloAny(self: *const Glances) bool {
        if (self.solo_chans != 0 or self.solo_voices != 0 or self.it_sum_solo) return true;
        for (self.chip_solo) |s| if (s) return true;
        for (self.dust_solo) |s| if (s) return true;
        for (self.dusk_solo) |s| if (s) return true;
        return false;
    }
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    opts: Opts,
    bind: Bind,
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
    /// rack means no sends. Over a virgin room it is byte-transparent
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

    /// Build the whole graph over `bind`. STRUCTURAL: nothing renders
    /// until this returns. Under `opts.jam` the keyboard's chip 0 is
    /// built first and outlives every content reload — the file dialog
    /// swap only rebuilds the players around the persistent chip.
    pub fn create(gpa: std.mem.Allocator, bind: Bind, glances: Glances, opts: Opts) !*Engine {
        const self = try gpa.create(Engine);
        self.* = .{
            .gpa = gpa,
            .opts = opts,
            .bind = bind,
            .glances = glances,
            .sid = sid_eng.SidEngine.init(opts.sample_rate),
        };
        errdefer self.destroy();
        if (opts.jam) {
            // one SID (8580 default for SW content, --sid-model
            // overrides) — built with THE SAMPLING KNOB the rig
            // carries (s64): every chip this Engine ever builds is
            _ = self.sid.addSid(
                bind.sid_model,
                @enumFromInt(@intFromEnum(bind.rig.quality)),
            ) catch {
                self.sid_ok = false;
            };
        }
        if (opts.loop == .once) self.vmap = try gpa.create(pl.VisitedMap);
        try self.build(bind, glances);
        return self;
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
    /// torn down (or fresh from `create`). `bind` and `glances` are the
    /// document and the performance state AS OF NOW — a rebuild after a
    /// content swap reads the swapped content, and the newborn player is
    /// armed with the glances that survive it (s105: a glance survives a
    /// device-stopped rebuild; only the content-replacing roads clear
    /// their words first).
    pub fn build(self: *Engine, bind: Bind, glances: Glances) !void {
        self.bind = bind;
        self.glances = glances;
        const a = self.gpa;
        const rate = self.opts.sample_rate;
        const rig = bind.rig;
        const sw_rig = &self.sw_rig;
        const sid = &self.sid;

        if (bind.module) |m| {
            const p = try a.create(pl.Player);
            self.player = p;
            p.* = pl.Player.init(m, rate);
            p.loop_song = self.opts.loop == .forever;
            // the song-end oracle: (order,row,loop-state) repeats end it
            if (self.vmap) |vm| p.wireVisited(vm);
            p.wireRoom(bind.room, bind.room_gen); // M17: before the device
            p.wireAuto(&self.auto); // M33: ... and where the grid's sends land
            p.wireProbe(&self.tap.probe); // XVIII: ... and the scope's own ring
        }
        // THE JAM READS THE LIVE ARRAYS, both of them (s44): the loose pool
        // (S##) and the module's own bank (W##), in the rack's order. They
        // used to arrive concatenated into one allocation copied here, and
        // that copy is exactly how far behind the jam fell — an edit to a
        // W## was audible from the song on its next note and never from the
        // keyboard, in every session shape that carries an .swm.
        sw_rig.jam.pool = bind.pool;
        sw_rig.jam.bank = if (bind.swm) |sm| sm.instruments else &.{};
        // the jam auditions the ACTIVE chord table (s37): the module's when
        // an .swm is present, else the session's own — so "nudge a chord,
        // hit a key, HEAR it" works in every session shape
        if (bind.swm) |sm| {
            sw_rig.jam.chords_src = &sm.chords;
            sw_rig.jam.chord_bases_src = &sm.chord_bases;
        } else {
            sw_rig.jam.chords_src = bind.chords;
            sw_rig.jam.chord_bases_src = bind.chord_bases;
        }
        if (bind.swm) |sm| {
            const p = try a.create(swplayer.SwPlayer);
            self.sw_player = p;
            p.* = swplayer.SwPlayer.init(sm, bind.subtune);
            if (bind.module == null) sw_rig.song = p; // lane-driven .song mode
            // the module's chips: a .sws/.swt/.swq needs its OTHER chips
            // (boot only ever made one, and chip 2's writes would land on
            // a null slot in silence) — and ONE recipe gives chip 0 the
            // rig's model, pan and quality too, the way every render
            // always did (XXI.a: the live road kept its permanent chip
            // for a 1SID module and never published the .zon's pan on it)
            if (self.sid_ok) try addSwmSids(sid, sm, bind.sid_model, rig);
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
        if (bind.module != null and bind.swm == null and rig.activeCount() > 0 and self.sid_ok) {
            try wireHybrid(
                a,
                self.player.?,
                &self.live,
                sid,
                bind.pool,
                rig,
                glances.sid_mute,
                bind.chords,
                bind.chord_bases,
            );
            sw_rig.it_playing = &self.player.?.playing;
            sw_rig.setMode(.hybrid);
            sid.enabled.store(true, .release);
        }
        if (self.sid_ok) {
            if (self.opts.jam) sid.setLane(swrig.LANE_JAM, 50.0); // jam lane
            if (self.sw_player) |sp| {
                if (bind.module != null) {
                    // M8 co-playback: NO song lane — the IT player fires the
                    // SWM calls from its tick spans and renders the engine
                    const cp = try a.create(CoPlay);
                    cp.* = .{ .sw = sp, .engine = sid };
                    self.coplay = cp;
                    wireCoPlay(self.player.?, cp, bind.swm.?.header.fspeed);
                    sw_rig.it_playing = &self.player.?.playing;
                    sw_rig.setMode(.hybrid);
                } else {
                    // standalone SWM: the transport on lane 3 at fspeed x 50 Hz
                    sid.setLane(
                        swrig.LANE_SONG,
                        50.0 * @as(f64, @floatFromInt(bind.swm.?.header.fspeed)),
                    );
                    sw_rig.setMode(.song);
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
        sid.wireRoom(bind.room, bind.room_gen);
        sid.wireAuto(&self.auto);
        sid.wireProbe(&self.tap.probe);
        self.master.wire(bind.room, bind.room_gen, rate);
        // M32: ... and the SEND FX rack, between the two. It is built ONCE
        // per Engine (a megabyte of delay lines is not worth rebuilding
        // for a file open) and re-wired here, because the PLAYER changes
        // with the graph and the delay counts its rows off that player's
        // clock. Out of memory is not fatal: no rack means no sends, and
        // the room's units simply never sound.
        if (self.fx == null) {
            if (a.create(fxm.FxRack)) |rack| {
                rack.* = .{};
                self.fx = rack;
            } else |_| {}
        }
        if (self.fx) |rack| {
            rack.wire(bind.room, bind.room_gen, rate);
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
        self.build(self.bind, self.glances) catch |e| {
            self.teardown();
            return e;
        };
    }

    /// XIII — ARM THE DUST SLOTS the rig asks for, and park the rest. Runs
    /// inside the device-stopped cycle (build's own), which is the one
    /// place a reSID instance may be constructed or destroyed.
    fn wireDust(self: *Engine) !void {
        const rig = self.bind.rig;
        const want = rig.dustCount() > 0;
        if (want and self.dust == null) {
            const r = self.gpa.create(dustrack.DustRack) catch return;
            r.* = dustrack.DustRack.init(self.opts.sample_rate);
            self.dust = r;
        }
        const rack = self.dust orelse return;
        // XIII.b+ — the console: its knobs travel by generation, so this is
        // wired once and never again (the SidEngine's own contract), and the
        // mask composer publishes the strip glances over it.
        rack.wireRoom(self.bind.room, self.bind.room_gen);
        rack.wireAuto(&self.auto); // XIII.e: ... and the grid's own sends
        rack.wireProbe(&self.tap.probe);
        for (0..sidrig.MAX_DUST) |s| {
            if (rig.dust[s].on) {
                rack.arm(
                    s,
                    self.bind.dust_bank,
                    rig.dust[s].patch,
                    rig.dust[s].model, // XV — the SLOT's chip, not the patch's
                    rig.quality,
                ) catch rack.park(s);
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
        const rig = self.bind.rig;
        const want = rig.duskCount() > 0;
        if (want and self.dusk == null) {
            const r = self.gpa.create(duskrack.DuskRack) catch return;
            r.* = duskrack.DuskRack.init(self.opts.sample_rate, self.gpa);
            self.dusk = r;
        }
        const rack = self.dusk orelse return;
        // XIV.b+ — the console: its knobs travel by generation, wired once
        // and never again (wireDust's contract, one bank over); the mask
        // composer publishes the strip glances over it.
        rack.wireRoom(self.bind.room, self.bind.room_gen);
        rack.wireAuto(&self.auto); // XIV.f: ... and the grid's own sends
        rack.wireProbe(&self.tap.probe);
        // the frames: every K## resolved against the LIVE sample bank, on
        // the one road where the swap is safe. A session with no module
        // still gets the built-in table (sample $00 needs no bank).
        rack.buildSets(
            self.bind.dusk_bank,
            if (self.bind.module) |m| m.samples else &.{},
        );
        for (0..sidrig.MAX_DUSK) |s| {
            if (rig.dusk[s].on) {
                rack.arm(s, self.bind.dusk_bank, rig.dusk[s].patch) catch rack.park(s);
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
    /// halted)? An Engine with nothing to play has ended already.
    pub fn ended(self: *const Engine) bool {
        if (self.player) |p| return p.ended;
        if (self.sw_player) |sp| return sp.ended();
        return true;
    }

    /// Frames the IT player actually mixed since its last restart — the
    /// sample clock M39's exact cut reads (0 without an IT player).
    pub fn framesMixed(self: *const Engine) u64 {
        return if (self.player) |p| p.frames_done else 0;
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
        const rig = self.bind.rig;
        const solo_any = g.soloAny();
        // PCM channels = everything the rig does NOT bind to a chip (the
        // sdMask) — free-form rigs put voices below SD_BASE, so the mask
        // is the truth, never the home arithmetic
        const sd = rig.sdMask();
        var glance: u64 = 0;
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            if ((sd >> @intCast(chan)) & 1 == 1) continue; // engine's job
            var sup = g.it_sum_mute;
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
                // clearSidPanMute); solo still speaks CHANNELS, and the
                // chip:voice -> channel truth is the RIG's binding
                var sup = g.chip_mute[c] or
                    (g.sid_mute >> @intCast(c * 3 + v)) & 1 == 1;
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
    /// `setGlances` would recompose over it.
    pub fn setSolo(self: *Engine, so: Solo) void {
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
    /// buffer longer than the FX bus is sliced here, so the rack never
    /// has to refuse a span whole. ONE thread; no lock, no allocation.
    pub fn render(self: *Engine, out: []f32) void {
        var off: usize = 0;
        while (off < out.len) {
            const n: usize = @min(out.len - off, fxm.FX_SPAN * 2);
            self.renderSpan(out[off .. off + n]);
            off += n;
        }
    }

    fn renderSpan(self: *Engine, out: []f32) void {
        @memset(out, 0);
        const frames = out.len / 2;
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

/// A Bind over a test's own pinned document pieces.
const TestDoc = struct {
    rig: sidrig.Rig = sidrig.Rig.init(),
    room: dsp.Room = .{},
    room_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    chords: []u8 = &.{},
    chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),

    fn bind(self: *const TestDoc, m: ?*itf.Module) Bind {
        return .{
            .module = m,
            .rig = &self.rig,
            .room = &self.room,
            .room_gen = &self.room_gen,
            .chords = &self.chords,
            .chord_bases = &self.chord_bases,
            .dust_bank = &self.dust_bank,
            .dusk_bank = &self.dusk_bank,
        };
    }
};

test "graph: two Engines in one process do not share a tap (DESIGN-LIBDUET § 7.4)" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    const doc = try gpa.create(TestDoc);
    defer gpa.destroy(doc);
    doc.* = .{};
    const a = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
    defer a.destroy();
    const b = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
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
    const m = try testModule(gpa);
    defer m.deinit();
    const doc = try gpa.create(TestDoc);
    defer gpa.destroy(doc);
    doc.* = .{};
    const big = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
    defer big.destroy();
    const small = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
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
    const m = try testModule(gpa);
    defer m.deinit();
    const doc = try gpa.create(TestDoc);
    defer gpa.destroy(doc);
    doc.* = .{};
    doc.rig.chips[0].model = .mos8580; // chip 0 at its home, 52..54
    const eng = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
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
    const m = try testModule(gpa);
    defer m.deinit();
    const doc = try gpa.create(TestDoc);
    defer gpa.destroy(doc);
    doc.* = .{};
    const bare = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000 });
    defer bare.destroy();
    try t.expect(bare.sid.sids[0] == null);
    try t.expectEqual(swrig.SidRig.Mode.off, bare.sw_rig.getMode());
    try t.expect(!bare.sid.enabled.load(.acquire));
    const keys = try Engine.create(gpa, doc.bind(m), .{}, .{ .sample_rate = 48000, .loop = .forever, .jam = true });
    defer keys.destroy();
    try t.expect(keys.sid.sids[0] != null);
    try t.expect(keys.sid.lanes[swrig.LANE_JAM].active);
    // the address space is 36 slots wide from the first frame, so a
    // chipless song sits in jam mode — the loose-pool session's warm lane
    var pool: [2]swinst.SwInstrument = .{ swinst.defaultInstrument(), swinst.defaultInstrument() };
    var b = doc.bind(m);
    b.pool = &pool;
    keys.teardown();
    try keys.build(b, .{});
    try t.expectEqual(swrig.SidRig.Mode.jam, keys.sw_rig.getMode());
    try t.expect(keys.sid.sids[0] != null); // survived the cycle
}
