//! THE BOUNCE (M18): the offline render as a STEPPING JOB.
//!
//! One construction, three callers: `--render` (the CLI loops it to
//! completion), the export popup (a few spans per UI frame — chunked
//! in the frame loop, NO thread, m64's ruling), and the stems loop
//! (one fresh job per strip). The job owns everything the render
//! needs — its Room COPY, `room_gen`, the MasterChain, Player,
//! VisitedMap, engines, the streaming writer — so a live session and
//! a running bounce never share mutable state. `wireRoom`/`mc.wire`
//! point INTO the job: it is heap-created and MUST NOT MOVE (the
//! Session's own rule, one struct over).
//!
//! The audio path is the live callback's, function for function:
//! `p.render → mc.process` (device.zig renders the same two names).
//! A bounce over a virgin room is byte-identical to the pre-M17
//! render BY CONSTRUCTION (bypass = the literal old code path), and
//! the CLI and the popup are byte-identical to each other because
//! they are this file.
//!
//! The wiring glue (LiveRig, CoPlay, wireHybrid, addSwmSids) lives
//! here now and the live graph imports it — the one-chip-loop law:
//! glue exists ONCE, or fixing one copy misses the other.

const std = @import("std");
const itf = @import("it/format.zig");
const pl = @import("player/player.zig");
const wav = @import("audio/wav.zig");
const dsp = @import("audio/dsp.zig");
const fxm = @import("audio/fx.zig"); // THE SEND FX (M32)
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

/// The render span. 4096 frames — the offline block size since M4;
/// progress granularity for the popup's bar (~85 ms at 48 kHz).
pub const CHUNK = 4096;

// ------------------------------------------------------------ the glue
// Moved verbatim from main.zig (I.4a). The comments are the originals.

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
    // (live sessions recompose glances on top via publishMixMasks).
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

// ------------------------------------------------------------- the job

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

pub const Sink = enum { file, mem };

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

pub const Spec = struct {
    sample_rate: u32,
    /// The output path (.file sink). The job never overwrites checks —
    /// uniquify BEFORE building the spec (uniquePath below).
    path: []const u8 = "",
    format: wav.Format = .pcm16,
    sink: Sink = .file,
    /// The cap, in frames — ALWAYS set (AUTO length backs itself with a
    /// safety cap). The VisitedMap end may fire first; the file is cut
    /// at the exact frame either way.
    max_frames: u64,
    /// 0 = no fade. Otherwise the tail ring holds this many frames and
    /// finalize applies the cos^2 ramp — natural end included (m64's
    /// ruling: fade is ALWAYS available).
    fade_frames: u64 = 0,

    module: ?*itf.Module = null,
    swm: ?*swmod.SwModule = null,
    subtune: u8 = 0,
    /// SWI pool for hybrid chips (module + rig present).
    pool: []const swinst.SwInstrument = &.{},
    /// The hybrid rig — pass null for no SID channels (and for co-play,
    /// which is either/or with hybrid by the session-5 rule).
    rig: ?sidrig.Rig = null,
    /// Chip model for SWM chips (standalone and co-play).
    model: sid_eng.Model = .mos8580,
    /// The room, BY VALUE — the honesty switch is literally this field:
    /// the session's snapshot (WITH THE ROOM) or `.{}` (BARE SONG).
    room: dsp.Room = .{},
    /// Saved per-voice SID mutes (a `.zon` room fact). BARE passes 0.
    sid_mute: u16 = 0,
    /// The session/project chord table (s37) — the hybrid chips play
    /// it; the job copies it into its own pinned buffer.
    chords: []const u8 = &.{},
    /// XIII — DUST's patch bank, BY VALUE (the room's own rule): the
    /// job copies it, so a render is a pure function of the file and
    /// nothing the session edits mid-bounce can move a sample.
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    /// XIV — DUSK's K## bank, the same rule.
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),
    solo: ?Solo = null,
    /// M39: the block bounce's strip — either/or with `solo` in
    /// practice (the bounce is its own kind of solo).
    scope: ?BlockScope = null,
};

pub const Stats = struct {
    frames: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,
    /// max compressor / limiter gain reduction over the render, dB
    /// (0 when bypassed) — the mastering receipt.
    gr_comp_db: f32 = 0,
    gr_lim_db: f32 = 0,
};

pub const Status = union(enum) { running, done: Stats };

pub const Job = struct {
    alloc: std.mem.Allocator,
    spec: Spec,

    // The job's own room — wireRoom/mc.wire point at THESE, which is
    // why a Job is heap-created and never moves.
    room: dsp.Room,
    room_gen: std.atomic.Value(u32),
    /// ... and the layer the GRID's sends land in (M33). The job owns
    /// its own, cleared at wire time, so a bounce hears exactly the
    /// automation the song writes and nothing the live session left
    /// behind.
    auto: fxm.Auto = .{},
    mc: dsp.MasterChain = .{},
    /// THE SEND FX (M32) — allocated only when a unit is actually
    /// armed (a megabyte of delay lines is not worth carrying for a
    /// render that has no echo in it).
    fx: ?*fxm.FxRack = null,

    p: ?*pl.Player = null,
    vmap: ?*pl.VisitedMap = null,
    engine: ?*sid_eng.SidEngine = null,
    live: LiveRig = .{},
    // the job's own chord table (s37) — the hybrid chips point HERE,
    // which is one more reason a Job is heap-created and never moves
    chords_buf: [swmod.CHORDS_CAP]u8 = @splat(0),
    chords: []u8 = &.{},
    chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    sw_player: ?*swplayer.SwPlayer = null,
    coplay: ?*CoPlay = null,
    sw_rig: ?*swrig.SidRig = null,
    /// XIII — DUST offline. The I.4a lesson BY NAME: both wiring gaps
    /// that session found were offline roads missing what the live path
    /// had, so the synth is wired here in the same breath as the live
    /// one. A `.zon` with armed slots renders them; `--bare` KEEPS them
    /// (DUST is the song, not the room).
    dust: ?*dustrack.DustRack = null,
    /// The job's own copy of the patch bank — pinned, like the chords,
    /// because the slots hold a pointer into it and a Job never moves.
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    /// XIV — DUSK offline, the same I.4a law: the rack owns the frame
    /// memory (built once at wire time — the job's graph is its own
    /// device-stopped cycle) and the bank is pinned like DUST's.
    dusk: ?*duskrack.DuskRack = null,
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),

    writer: ?wav.StreamWriter = null,
    mem: std.ArrayList(f32) = .{},
    /// the fade ring: the last fade_frames*2 samples in flight
    tail: []f32 = &.{},
    tail_fill: usize = 0,
    tail_pos: usize = 0,

    total: u64 = 0, // frames rendered AND accounted (written + ring)
    peak: f32 = 0,
    clips: u64 = 0,
    /// Peak since the stepping caller last read it — the popup's
    /// waveform-envelope bar. Same thread (the job is stepped, never
    /// shared), so a plain field: read it, zero it, fold it into a
    /// bar slot.
    ui_peak: f32 = 0,
    done: bool = false,
    stats: Stats = .{},

    pub fn create(alloc: std.mem.Allocator, spec: Spec) !*Job {
        const self = try alloc.create(Job);
        self.* = .{
            .alloc = alloc,
            .spec = spec,
            .room = spec.room,
            .room_gen = std.atomic.Value(u32).init(1),
        };
        // the chord table into the job's own pinned buffer (s37)
        const cn = @min(spec.chords.len, self.chords_buf.len);
        @memcpy(self.chords_buf[0..cn], spec.chords[0..cn]);
        self.chords = self.chords_buf[0..cn];
        swmod.computeChordBases(self.chords, &self.chord_bases);
        errdefer self.destroy();
        try self.wireUp();
        return self;
    }

    /// The construction is runRender's, line for line, so the wiring
    /// order (and therefore every byte) survives the extraction. The
    /// TWO I.4a gap fixes are marked.
    fn wireUp(self: *Job) !void {
        const spec = &self.spec;
        if (spec.module) |m| {
            const p = try self.alloc.create(pl.Player);
            self.p = p;
            p.* = pl.Player.init(m, spec.sample_rate);
            p.loop_song = false;
            // the song-end oracle: (order,row,loop-state) repeats end it
            const vmap = try self.alloc.create(pl.VisitedMap);
            self.vmap = vmap;
            p.wireVisited(vmap);
            p.playing.store(true, .release);
            p.wireRoom(&self.room, &self.room_gen);
            p.wireAuto(&self.auto);
        }
        self.mc.wire(&self.room, &self.room_gen, spec.sample_rate);
        // THE STEMS LAW, one axis over (M18: stems carry linear stages
        // only, so they still sum to the mix). Delay, reverb and chorus
        // are linear and ride along; the DRIVE's waveshaper and every
        // DUCK are not, so a stem pass silences them and the receipt
        // says so.
        if (spec.solo != null) {
            self.room.fx.drive.on = false;
            self.room.fx.delay.duck = 0;
            self.room.fx.reverb.duck = 0;
            self.room.fx.chorus.duck = 0;
            self.room.fx.drive.duck = 0;
        }
        if (fxm.anyLive(&self.room.fx)) {
            const rack = try self.alloc.create(fxm.FxRack);
            rack.* = .{};
            self.fx = rack;
            rack.wire(&self.room, &self.room_gen, spec.sample_rate);
            if (self.p) |p| {
                p.wireFx(rack);
                rack.clock = &p.snapshot; // rows, from this render's own clock
            }
        }

        if (spec.module != null) {
            // M7 hybrid: designated SID channels play SWI instruments.
            // EITHER/OR, restated here (s58): a co-play job's rig carries
            // the MODULE's chips now — model and pan, no channels — so
            // the presence of an `.swm` is what says which half owns the
            // engine, exactly as it does in the live session.
            if (spec.rig) |r| {
                if (spec.swm == null and r.activeCount() > 0) {
                    const e = try self.alloc.create(sid_eng.SidEngine);
                    self.engine = e;
                    e.* = sid_eng.SidEngine.init(spec.sample_rate);
                    e.enabled.store(true, .release); // no lanes: player spans clock it
                    e.wireRoom(&self.room, &self.room_gen);
            e.wireAuto(&self.auto);
                    var rr = r;
                    try wireHybrid(self.alloc, self.p.?, &self.live, e, spec.pool, &rr, spec.sid_mute, &self.chords, &self.chord_bases);
                }
            }
            // M8 co-playback: the SWM transport rides the tracker ticks
            if (spec.swm) |sm| {
                const e = try self.alloc.create(sid_eng.SidEngine);
                self.engine = e;
                e.* = sid_eng.SidEngine.init(spec.sample_rate);
                try addSwmSids(e, sm, spec.model, if (spec.rig) |*r| r else null);
                e.enabled.store(true, .release); // no lanes: player spans clock it
                // I.4a GAP FIX: the co-play branch never wired the room —
                // chip faders/EQs and per-voice mutes were dropped offline
                // while the live session applied them (M18).
                e.wireRoom(&self.room, &self.room_gen);
            e.wireAuto(&self.auto);
                const sp = try self.alloc.create(swplayer.SwPlayer);
                self.sw_player = sp;
                sp.* = swplayer.SwPlayer.init(sm, spec.subtune);
                sp.playing.store(true, .release);
                const cp = try self.alloc.create(CoPlay);
                self.coplay = cp;
                cp.* = .{ .sw = sp, .engine = e };
                wireCoPlay(self.p.?, cp, sm.header.fspeed);
                // I.4a GAP FIX, second half: the saved per-voice mutes.
                // AFTER wireCoPlay — the live session's leadRoll also runs
                // before publishMixMasks lands the mask.
                e.gate_mask.store(spec.sid_mute, .release);
            }
        } else if (spec.swm) |sm| {
            // standalone SWM: the transport on lane 3 at fspeed x 50 Hz
            const e = try self.alloc.create(sid_eng.SidEngine);
            self.engine = e;
            e.* = sid_eng.SidEngine.init(spec.sample_rate);
            try addSwmSids(e, sm, spec.model, if (spec.rig) |*r| r else null);
            e.setLane(swrig.LANE_SONG, 50.0 * @as(f64, @floatFromInt(sm.header.fspeed)));
            // I.4a GAP FIX: runRenderSwm applied NO room and NO sid_mute
            // at all — a .zon's mixer was silently ignored (M18).
            e.wireRoom(&self.room, &self.room_gen);
            e.wireAuto(&self.auto);
            const sp = try self.alloc.create(swplayer.SwPlayer);
            self.sw_player = sp;
            sp.* = swplayer.SwPlayer.init(sm, spec.subtune);
            sp.playing.store(true, .release);
            const rig = try self.alloc.create(swrig.SidRig);
            self.sw_rig = rig;
            rig.* = .{ .song = sp };
            rig.setMode(.song);
            e.frame_ctx = rig;
            e.frame_fn = swrig.SidRig.frameFn;
            e.enabled.store(true, .release);
            e.gate_mask.store(spec.sid_mute, .release);
        }

        // XIII — DUST: one instance per armed slot, wired to the player
        // exactly as the live graph wires it (wireDust's twin).
        if (spec.module != null) if (spec.rig) |r| {
            if (r.dustCount() > 0 and spec.swm == null) {
                const d = try self.alloc.create(dustrack.DustRack);
                self.dust = d;
                d.* = dustrack.DustRack.init(spec.sample_rate);
                // XIII.b+ — THE CONSOLE, offline (the I.4a lesson by
                // name: an offline road missing what the live path has).
                // `--bare` hands this job a virgin room, which is
                // exactly the bypassed strip.
                d.wireRoom(&self.room, &self.room_gen);
                d.wireAuto(&self.auto); // XIII.e: ... and the grid's sends
                self.dust_bank = spec.dust_bank;
                for (0..sidrig.MAX_DUST) |i| {
                    if (!r.dust[i].on) continue;
                    d.arm(i, &self.dust_bank, r.dust[i].patch, r.dust[i].model, r.quality) catch
                        d.park(i);
                }
                d.enabled.store(d.anyOn(), .release);
                const p = self.p.?;
                for (0..sidrig.MAX_DUST) |i|
                    p.dust[i] = if (d.on[i]) &d.slots[i] else null;
                p.dust_mask = r.dustMask();
                if (d.anyOn()) {
                    p.dust_render_fn = dustrack.DustRack.renderFn;
                    p.dust_render_ctx = d;
                }
            }
        };

        // XIV — DUSK offline: wireDusk's twin, the same I.4a law. The
        // job IS a device-stopped world, so the frame memory is built
        // right here, against the module's own sample bank.
        if (spec.module) |m| if (spec.rig) |r| {
            if (r.duskCount() > 0 and spec.swm == null) {
                const d = try self.alloc.create(duskrack.DuskRack);
                self.dusk = d;
                d.* = duskrack.DuskRack.init(spec.sample_rate, self.alloc);
                // XIV.b+ — THE CONSOLE, offline (the I.4a lesson by
                // name, dust's wiring one bank over). `--bare` hands
                // this job a virgin room, which is the bypassed strip.
                d.wireRoom(&self.room, &self.room_gen);
                d.wireAuto(&self.auto); // XIV.f: ... and the grid's sends
                self.dusk_bank = spec.dusk_bank;
                d.buildSets(&self.dusk_bank, m.samples);
                for (0..sidrig.MAX_DUSK) |i| {
                    if (!r.dusk[i].on) continue;
                    d.arm(i, &self.dusk_bank, r.dusk[i].patch) catch d.park(i);
                }
                d.enabled.store(d.anyOn(), .release);
                const p = self.p.?;
                for (0..sidrig.MAX_DUSK) |i|
                    p.dusk[i] = if (d.on[i]) &d.slots[i] else null;
                p.dusk_mask = r.duskMask();
                if (d.anyOn()) {
                    p.dusk_render_fn = duskrack.DuskRack.renderFn;
                    p.dusk_render_ctx = d;
                }
            }
        };

        // The stem selection: mute masks over everything but the strip.
        // PCM channels via glance_mute (a muted voice still advances
        // bit-for-bit — stems stay sample-aligned); SID via the gate
        // mask at the register funnel. SID-BOUND pattern channels keep
        // their glance bits 0 — their audio lives behind the gate mask,
        // not the PCM path.
        if (spec.solo) |so| {
            const sd: u64 = if (self.p) |p| p.sid_mask else 0;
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
                    if (self.p) |p| {
                        p.glance_mute.store(all & ~sd, .monotonic);
                        _ = p.chan_setup_gen.fetchAdd(1, .release);
                    }
                    if (self.engine) |e| e.gate_mask.store(0xFFF, .release);
                    if (self.dust) |d|
                        d.mute.store(0b1111 & ~(@as(u8, 1) << @intCast(sl)), .release);
                },
                // XIV.b+ — a DUSK stem: every PCM channel glanced off,
                // every chip gated, DUST whole-muted (above), and the
                // one slot's bit cleared out of DUSK's own mask
                .dusk => |sl| {
                    if (self.p) |p| {
                        p.glance_mute.store(all & ~sd, .monotonic);
                        _ = p.chan_setup_gen.fetchAdd(1, .release);
                    }
                    if (self.engine) |e| e.gate_mask.store(0xFFF, .release);
                    if (self.dusk) |d|
                        d.mute.store(0xFF & ~(@as(u8, 1) << @intCast(sl)), .release);
                },
                .chan => |c| {
                    if (self.p) |p| {
                        const keep = @as(u64, 1) << @intCast(c);
                        p.glance_mute.store((all & ~keep) & ~sd, .monotonic);
                        _ = p.chan_setup_gen.fetchAdd(1, .release);
                    }
                    if (self.engine) |e| e.gate_mask.store(0xFFF, .release);
                },
                .chip => |k| {
                    if (self.p) |p| {
                        p.glance_mute.store(all & ~sd, .monotonic);
                        _ = p.chan_setup_gen.fetchAdd(1, .release);
                    }
                    const kk: u4 = @intCast(k);
                    const gate: u16 = 0xFFF & ~(@as(u16, 0b111) << (kk * 3));
                    // the saved per-voice mutes still apply INSIDE the
                    // solo'd chip — a muted voice is an editorial fact
                    if (self.engine) |e| e.gate_mask.store(gate | spec.sid_mute, .release);
                },
            }
        }

        // M39 THE BLOCK BOUNCE: F3 of the strip with everything
        // unselected muted. The masks land exactly as the stem road
        // above lands its solo; the row strip is the player's own
        // RowLimit law (set AFTER startPatternAt — restart wipes it).
        if (spec.scope) |sc| {
            if (self.p) |p| {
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
            if (self.engine) |e| e.gate_mask.store(sc.gate, .release);
            if (self.dust) |d| d.mute.store(sc.dust, .release);
            if (self.dusk) |d| d.mute.store(sc.dusk, .release);
        }
        // PRIME the gate latch (s104): the job's masks — the scope's,
        // a stem's, the saved sid_mute — are all stored before the
        // first render span, but the first TICK's note-ons land
        // before the first span head. Latching now means a masked
        // voice is BORN gated instead of singing one chunk first.
        if (self.engine) |e| e.applyGateMask();

        switch (spec.sink) {
            .file => self.writer = try wav.streamBegin(spec.path, spec.sample_rate, spec.format, 2),
            .mem => {},
        }
        if (spec.fade_frames > 0)
            self.tail = try self.alloc.alloc(f32, @intCast(spec.fade_frames * 2));
    }

    fn ended(self: *const Job) bool {
        if (self.p) |p| return p.ended;
        if (self.sw_player) |sp| return sp.ended();
        return true;
    }

    /// Render up to `spans` full CHUNK-frame spans. The WRITE is cut at
    /// the cap (the span prefix is deterministic, so a truncated full
    /// span is byte-identical to the same frames of an exact render) —
    /// this is the I.4a fix for --seconds overshooting by up to 4095
    /// frames.
    pub fn step(self: *Job, spans: u32) !Status {
        if (self.done) return .{ .done = self.stats };
        var buf: [CHUNK * 2]f32 = undefined;
        var s: u32 = 0;
        while (s < spans) : (s += 1) {
            if (self.ended() or self.total >= self.spec.max_frames)
                return .{ .done = try self.finalize() };
            @memset(buf[0..], 0);
            var taps = fxm.Taps{};
            if (self.fx) |f| {
                if (f.begin(CHUNK)) taps = f.taps(0, CHUNK);
            }
            if (self.p) |p| p.render(buf[0..]) else if (self.engine) |e|
                e.render(buf[0..], taps);
            if (self.fx) |f| f.process(buf[0..]);
            self.mc.process(buf[0..]);
            const remain = self.spec.max_frames - self.total;
            var take: usize = @intCast(@min(@as(u64, CHUNK), remain));
            if (self.spec.scope != null) {
                if (self.p) |p| {
                    // M39: the strip ends at an exact frame — never
                    // push the chunk's silence past the cut (a bounce
                    // with trailing zeros is not loopable). frames_done
                    // counts what the player actually mixed; total is
                    // what we pushed, 1:1 until the cap.
                    const mixed: u64 = p.frames_done - self.total;
                    take = @min(take, @as(usize, @intCast(mixed)));
                }
            }
            try self.push(buf[0 .. take * 2]);
            self.total += take;
        }
        if (self.ended() or self.total >= self.spec.max_frames)
            return .{ .done = try self.finalize() };
        return .running;
    }

    /// Run to completion (the CLI's loop; the popup steps instead).
    pub fn runToEnd(self: *Job) !Stats {
        while (true) {
            switch (try self.step(16)) {
                .running => {},
                .done => |st| return st,
            }
        }
    }

    /// Everything that reaches the sink passes here — so peak and the
    /// clip count describe the FILE (post-fade), not the raw render:
    /// the receipt never claims a peak the fade already took away.
    fn emit(self: *Job, s: []const f32) !void {
        for (s) |v| {
            const a = @abs(v);
            if (a > self.peak) self.peak = a;
            if (a > self.ui_peak) self.ui_peak = a;
            if (a > 1.0) self.clips += 1;
        }
        if (self.writer) |*w| try w.append(s) else try self.mem.appendSlice(self.alloc, s);
    }

    /// Samples flow THROUGH the fade ring into the sink: the ring always
    /// holds the newest fade_frames, finalize ramps whatever it holds.
    fn push(self: *Job, samples: []const f32) !void {
        if (self.tail.len == 0) return self.emit(samples);
        var d = samples;
        while (d.len > 0) {
            if (self.tail_fill < self.tail.len) {
                const n: usize = @min(self.tail.len - self.tail_fill, d.len);
                @memcpy(self.tail[self.tail_fill..][0..n], d[0..n]);
                self.tail_fill += n;
                d = d[n..];
            } else {
                const n: usize = @min(self.tail.len - self.tail_pos, d.len);
                try self.emit(self.tail[self.tail_pos..][0..n]);
                @memcpy(self.tail[self.tail_pos..][0..n], d[0..n]);
                self.tail_pos += n;
                if (self.tail_pos == self.tail.len) self.tail_pos = 0;
                d = d[n..];
            }
        }
    }

    fn finalize(self: *Job) !Stats {
        if (self.done) return self.stats;
        if (self.tail.len > 0 and self.tail_fill > 0) {
            // materialize the ring in stream order, ramp, emit
            const scratch = try self.alloc.alloc(f32, self.tail_fill);
            defer self.alloc.free(scratch);
            if (self.tail_fill < self.tail.len) {
                @memcpy(scratch, self.tail[0..self.tail_fill]);
            } else {
                const head = self.tail.len - self.tail_pos;
                @memcpy(scratch[0..head], self.tail[self.tail_pos..]);
                @memcpy(scratch[head..], self.tail[0..self.tail_pos]);
            }
            const frames = self.tail_fill / 2;
            for (0..frames) |i| {
                const tt = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(frames));
                const c = @cos(0.5 * std.math.pi * tt);
                const g = c * c;
                scratch[i * 2] *= g;
                scratch[i * 2 + 1] *= g;
            }
            try self.emit(scratch);
        }
        if (self.writer) |*w| {
            try w.finish();
            self.writer = null;
        }
        self.stats = .{
            .frames = self.total,
            .peak = self.peak,
            .clips = self.clips,
            .gr_comp_db = @bitCast(self.mc.gr_pub[0].swap(0, .monotonic)),
            .gr_lim_db = @bitCast(self.mc.gr_pub[1].swap(0, .monotonic)),
        };
        self.done = true;
        return self.stats;
    }

    /// Abort mid-render: the partial file is discarded AND deleted —
    /// an aborted bounce leaves nothing behind (M18's receipt culture).
    pub fn abortDelete(self: *Job) void {
        if (self.writer) |*w| {
            w.discard();
            self.writer = null;
            std.fs.cwd().deleteFile(self.spec.path) catch {};
        }
    }

    pub fn destroy(self: *Job) void {
        if (self.writer) |*w| {
            w.discard();
            self.writer = null;
        }
        if (self.tail.len > 0) self.alloc.free(self.tail);
        self.mem.deinit(self.alloc);
        if (self.coplay) |cp| self.alloc.destroy(cp);
        if (self.sw_rig) |r| self.alloc.destroy(r);
        if (self.sw_player) |sp| self.alloc.destroy(sp);
        self.live.deinit(self.alloc);
        if (self.engine) |e| {
            e.deinit();
            self.alloc.destroy(e);
        }
        if (self.dust) |d| {
            d.deinit();
            self.alloc.destroy(d);
        }
        if (self.dusk) |d| {
            d.deinit();
            self.alloc.destroy(d);
        }
        if (self.fx) |f| self.alloc.destroy(f);
        if (self.vmap) |v| self.alloc.destroy(v);
        if (self.p) |p| self.alloc.destroy(p);
        self.alloc.destroy(self);
    }
};

// ----------------------------------------------------------- the names

/// If `path` exists, find the first free "-2", "-3", ... spelling
/// (before the extension; a dir just gets the suffix). The bounce
/// NEVER overwrites — this is the whole collision policy (M18).
pub fn uniquePath(buf: []u8, path: []const u8) ![]const u8 {
    if (!exists(path)) return path;
    const ext = std.fs.path.extension(path);
    const base = path[0 .. path.len - ext.len];
    var n: u32 = 2;
    while (n < 1000) : (n += 1) {
        const cand = try std.fmt.bufPrint(buf, "{s}-{d}{s}", .{ base, n, ext });
        if (!exists(cand)) return cand;
    }
    return error.TooManyBounces;
}

fn exists(p: []const u8) bool {
    std.fs.cwd().access(p, .{}) catch return false;
    return true;
}

// ------------------------------------------------------------- tests

const t = std.testing;

fn testModule(gpa: std.mem.Allocator) !*itf.Module {
    const m = try itf.Module.createSeeded(gpa, "bounce-test");
    errdefer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    var saw: [2000]i16 = undefined;
    for (&saw, 0..) |*s, i| s.* = @intCast((i % 200) * 250 - 25000);
    _ = try m.appendSample("saw", "saw.wav", 8363, 1, &saw);
    // ch0 plays the beep, ch1 the saw — distinct stems by construction
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 0] = .{ .note = 61, .ins = 1 };
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 1] = .{ .note = 57, .ins = 2 };
    m.patterns[0].cells[16 * itf.MAX_CHANNELS + 0] = .{ .note = 63, .ins = 1 };
    return m;
}

fn runMem(gpa: std.mem.Allocator, spec_in: Spec) !struct { data: []f32, stats: Stats } {
    var spec = spec_in;
    spec.sink = .mem;
    const job = try Job.create(gpa, spec);
    defer job.destroy();
    const st = try job.runToEnd();
    return .{ .data = try gpa.dupe(f32, job.mem.items), .stats = st };
}

test "render job: deterministic, and the cap cuts at the exact frame" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    const spec = Spec{ .sample_rate = 48000, .max_frames = 5000, .module = m };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    const b = try runMem(gpa, spec);
    defer gpa.free(b.data);
    try t.expectEqual(@as(u64, 5000), a.stats.frames);
    try t.expectEqual(@as(usize, 10000), a.data.len); // frames * 2, not span-rounded
    try t.expectEqualSlices(f32, a.data, b.data); // fixed-seed xorshift + zeroed DSP
    try t.expect(a.stats.peak > 0.05);
}

test "render job: the VisitedMap ends a song that ends" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    const r = try runMem(gpa, .{ .sample_rate = 48000, .max_frames = 600 * 48000, .module = m });
    defer gpa.free(r.data);
    // one pass of pattern 0 at 6/125 (0.12 s/row); the map ends it, not
    // the cap — allow span rounding for the span the end fires inside
    const expected: u64 = @as(u64, m.patterns[0].rows) * 5760; // rows * 0.12 s * 48 k
    try t.expect(r.stats.frames >= expected -| CHUNK);
    try t.expect(r.stats.frames <= expected + 2 * CHUNK);
    try t.expectEqual(r.stats.frames * 2, r.data.len);
}

test "render job: fade is the same render times the ramp, tail ~zero" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    const dry = try runMem(gpa, .{ .sample_rate = 48000, .max_frames = 48000, .module = m });
    defer gpa.free(dry.data);
    const wet = try runMem(gpa, .{
        .sample_rate = 48000,
        .max_frames = 48000,
        .fade_frames = 24000,
        .module = m,
    });
    defer gpa.free(wet.data);
    try t.expectEqual(dry.data.len, wet.data.len);
    const fade_start: usize = (48000 - 24000) * 2;
    // before the ring: byte-identical
    try t.expectEqualSlices(f32, dry.data[0..fade_start], wet.data[0..fade_start]);
    // inside: exactly dry * cos^2 (same floats, same multiply)
    var i: usize = fade_start;
    var frame: usize = 0;
    while (i < wet.data.len) : ({
        i += 2;
        frame += 1;
    }) {
        const tt = @as(f32, @floatFromInt(frame + 1)) / 24000.0;
        const c = @cos(0.5 * std.math.pi * tt);
        const g = c * c;
        try t.expectEqual(dry.data[i] * g, wet.data[i]);
        try t.expectEqual(dry.data[i + 1] * g, wet.data[i + 1]);
    }
    // and the last frame is inaudible
    try t.expect(@abs(wet.data[wet.data.len - 2]) < 1e-3);
    try t.expect(@abs(wet.data[wet.data.len - 1]) < 1e-3);
}

test "render job: stems sum to the mix (virgin room, the linear law)" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    const base = Spec{ .sample_rate = 48000, .max_frames = 24000, .module = m };
    const mix = try runMem(gpa, base);
    defer gpa.free(mix.data);
    var s0 = base;
    s0.solo = .{ .chan = 0 };
    const a = try runMem(gpa, s0);
    defer gpa.free(a.data);
    var s1 = base;
    s1.solo = .{ .chan = 1 };
    const b = try runMem(gpa, s1);
    defer gpa.free(b.data);
    try t.expectEqual(mix.data.len, a.data.len);
    try t.expectEqual(mix.data.len, b.data.len);
    var worst: f32 = 0;
    for (mix.data, a.data, b.data) |mv, av, bv| {
        const d = @abs(mv - (av + bv));
        if (d > worst) worst = d;
    }
    try t.expect(worst < 1e-5);
    // and each stem really is PART of the mix, not the whole of it
    var pa: f32 = 0;
    var pb: f32 = 0;
    for (a.data) |v| pa = @max(pa, @abs(v));
    for (b.data) |v| pb = @max(pb, @abs(v));
    try t.expect(pa > 0.01 and pb > 0.01);
}

test "M39 scoped job: CUT is sample-exact row math, deterministic" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    // 16 rows at speed 6 / tempo 125 / 48k: 16 * 6 * 960 frames, exact
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .module = m };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 16 * 6 * 960), a.stats.frames);
    try t.expectEqual(@as(usize, 16 * 6 * 960 * 2), a.data.len);
    const b = try runMem(gpa, spec);
    defer gpa.free(b.data);
    try t.expect(std.mem.eql(f32, a.data, b.data));
}

test "M39 scoped job: the channel masks are the stem law (linear sum)" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    var base = Spec{ .sample_rate = 48000, .max_frames = 500_000, .module = m };
    base.scope = .{ .pattern = 0, .row0 = 0, .row1 = 7 };
    const mix = try runMem(gpa, base);
    defer gpa.free(mix.data);
    var s0 = base;
    s0.scope.?.glance = ~@as(u64, 1); // ch0 only
    const a = try runMem(gpa, s0);
    defer gpa.free(a.data);
    var s1 = base;
    s1.scope.?.glance = ~@as(u64, 2); // ch1 only
    const b = try runMem(gpa, s1);
    defer gpa.free(b.data);
    try t.expectEqual(mix.data.len, a.data.len);
    var worst: f32 = 0;
    for (mix.data, a.data, b.data) |mv, av, bv| {
        const d = @abs(mv - (av + bv));
        if (d > worst) worst = d;
    }
    try t.expect(worst < 1e-5);
    var pa: f32 = 0;
    var pb: f32 = 0;
    for (a.data) |v| pa = @max(pa, @abs(v));
    for (b.data) |v| pb = @max(pb, @abs(v));
    try t.expect(pa > 0.01 and pb > 0.01);
}

test "M39 scoped job: RING adds exactly tail_frames after the sweep" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .module = m };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15, .tail_frames = 1234 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 16 * 6 * 960 + 1234), a.stats.frames);
}

test "M39 scoped job: a Cxx departure ends the strip at the jump tick" {
    const gpa = t.allocator;
    const m = try testModule(gpa);
    defer m.deinit();
    // C00 on row 8: row 8 still plays whole, then the wrap to row 0 is
    // a departure — 9 rows, not 16
    m.patterns[0].cells[8 * itf.MAX_CHANNELS + 0] = .{ .fx = 3, .fxparam = 0 };
    var spec = Spec{ .sample_rate = 48000, .max_frames = 500_000, .module = m };
    spec.scope = .{ .pattern = 0, .row0 = 0, .row1 = 15 };
    const a = try runMem(gpa, spec);
    defer gpa.free(a.data);
    try t.expectEqual(@as(u64, 9 * 6 * 960), a.stats.frames);
}

test "M39 bounceMasks: each family's silence lives in its own space" {
    var r = sidrig.Rig.init();
    r.chips[0].model = .mos8580;
    // an SD selection: chip 0's home channels 52..54
    var sc = bounceMasks(r, 52, 54);
    try t.expectEqual(@as(u16, 0xFF8), sc.gate); // voices 0..2 kept
    try t.expectEqual(@as(u8, 0xF), sc.dust);
    try t.expectEqual(@as(u8, 0xFF), sc.dusk);
    // SID-bound channels keep glance 0 (their silence is the gate's)
    try t.expect(sc.glance & r.sdMask() == 0);
    // every plain PCM channel is glanced off
    try t.expect(sc.glance & 1 == 1);
    // a DUST slot-1 selection (channel 49): slot bit 1 kept, chip gated
    sc = bounceMasks(r, 49, 49);
    try t.expectEqual(@as(u8, 0xD), sc.dust);
    try t.expectEqual(@as(u16, 0xFFF), sc.gate);
    // no rig (co-play): every chip is gated
    sc = bounceMasks(null, 0, 3);
    try t.expectEqual(@as(u16, 0xFFF), sc.gate);
    try t.expect(sc.glance & 0xF == 0);
}

test "M39 scoped job: a masked SD voice is BORN gated (the s104 leak)" {
    // m64's ear, mid hand-pass: a one-voice mark still carried the
    // OTHER voices. The masks were stored before the first render
    // span, but the first TICK's gate-ons landed before the first
    // span-head latch — every masked voice sang a whole chunk plus
    // its release. wireUp primes the latch now; this is the pin.
    // The chip plays SW's own default patch (the std patch) so the
    // test needs no fixture file and no pool road.
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "bounce-sd");
    defer m.deinit();
    // chip 0's home columns: voice 1 low, voice 2 high, voice 3 EMPTY
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 52] = .{ .note = 49, .ins = 1 };
    m.patterns[0].cells[0 * itf.MAX_CHANNELS + 53] = .{ .note = 85, .ins = 1 };
    var rig = sidrig.Rig.init();
    rig.chips[0].model = .mos8580;
    const pool = [_]swinst.SwInstrument{swinst.defaultInstrument()};
    var rms: [3]f64 = undefined;
    for (0..3) |v| {
        var sp = Spec{
            .sample_rate = 48000,
            .max_frames = 500_000,
            .module = m,
            .rig = rig,
            .pool = &pool,
        };
        var sc = bounceMasks(rig, 52 + v, 52 + v);
        sc.pattern = 0;
        sc.row0 = 0;
        sc.row1 = 7;
        sp.scope = sc;
        const r = try runMem(gpa, sp);
        defer gpa.free(r.data);
        var acc: f64 = 0;
        for (r.data) |x| acc += @as(f64, x) * x;
        rms[v] = @sqrt(acc / @as(f64, @floatFromInt(@max(r.data.len, 1))));
    }
    // the two sounding voices sound alone...
    try t.expect(rms[0] > 0.005);
    try t.expect(rms[1] > 0.005);
    // ... and the EMPTY voice's solo is SILENCE. Before the prime it
    // held both neighbours for a chunk + tails (rms near the mix's).
    try t.expect(rms[2] < 0.0005);
    try t.expect(rms[2] * 50.0 < rms[0]);
}

test "uniquePath: the first spelling is kept, collisions count up" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const p0 = try std.fs.path.join(gpa, &.{ root, "song.wav" });
    defer gpa.free(p0);
    var buf: [1024]u8 = undefined;
    try t.expectEqualStrings(p0, try uniquePath(&buf, p0));
    try std.fs.cwd().writeFile(.{ .sub_path = p0, .data = "x" });
    const q1 = try uniquePath(&buf, p0);
    try t.expect(std.mem.endsWith(u8, q1, "song-2.wav"));
    try std.fs.cwd().writeFile(.{ .sub_path = q1, .data = "x" });
    var buf2: [1024]u8 = undefined;
    const q2 = try uniquePath(&buf2, p0);
    try t.expect(std.mem.endsWith(u8, q2, "song-3.wav"));
    // a directory gets the same treatment (stems dirs)
    const d0 = try std.fs.path.join(gpa, &.{ root, "song-stems" });
    defer gpa.free(d0);
    try std.fs.cwd().makeDir(d0);
    const du = try uniquePath(&buf, d0);
    try t.expect(std.mem.endsWith(u8, du, "song-stems-2"));
}
