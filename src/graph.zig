//! `Engine`: everything that plays a `Song`, put together in one place. The programs' sound, an
//! export, the C library and the web player all come out of this one.
//!
//! Inside, in the order the sound goes: the IT player with its channels, the SID chips, the
//! synths DUST and DUSK, the send effects, the master. The IT player keeps the time, and the
//! chips and synths render within its ticks. A SID-Wizard module that plays alone keeps its own.
//!
//! Threads. One thread calls `render`, and only one. One other thread may call, while it does,
//! everything that plays, stops, seeks, loops, mutes, plays notes or asks for the position: those
//! only leave a word for the render thread, which takes it at the start of its next `render`.
//! What says "not while rendering" below must have the Engine alone: `create`, `build`,
//! `teardown`, `rebuild`, `destroy`, `setEndTail`, `setStemSolo`, `setScope`, and `edited` and
//! `takeFrames`, which fit between two renders.
//!
//! `render` takes no lock, allocates nothing and opens no file. All memory comes from `create`
//! and `build`. An Engine is made on the heap and never moves, for its parts point at each other.

const std = @import("std");
const atomic64 = @import("atomic.zig"); // for a u64 that two threads share: also on 32-bit machines
const itf = @import("it/format.zig");
const pl = @import("player/player.zig");
const dsp = @import("audio/dsp.zig");
const fxm = @import("audio/fx.zig");
const tapm = @import("audio/tap.zig");
const sid_eng = @import("sid/engine.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const swplayer = @import("sid/swplayer.zig");
const swrig = @import("sid/swrig.zig");
const swhy = @import("sid/swhybrid.zig");
const sidrig = @import("sid/rig.zig");
const dustm = @import("sid/dust.zig");
const dustrack = @import("sid/dustrack.zig");
const duskm = @import("sid/dusk.zig");
const duskrack = @import("sid/duskrack.zig");
const song_mod = @import("song.zig");
const events = @import("events.zig");
const inplace = @import("inplace.zig");

// ------------------------------------------- the player's wires to the chips

/// How the IT player gets the sound of the SID chips, a span at a time within its ticks.
pub const HybridWiring = struct {
    pub fn render(ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void {
        const e: *sid_eng.SidEngine = @ptrCast(@alignCast(ctx));
        e.renderAt(out, taps, level); // all chips that are on, summed
    }
};

/// Where one chip's register writes go: the engine, and which of its chips.
pub const ChipWire = struct {
    engine: *sid_eng.SidEngine,
    idx: usize,

    pub fn write(ctx: *anyopaque, addr: u8, val: u8) void {
        const w: *ChipWire = @ptrCast(@alignCast(ctx));
        w.engine.write(w.idx, addr, val);
    }
};

/// One chip as the IT player sees it: SID-Wizard's driver, and where that writes.
pub const RigChip = struct {
    hybrid: swhy.HybridSid = .{},
    wire: ChipWire = undefined,
};

/// The chips that are on. One that is off has no memory and costs no time.
pub const LiveRig = struct {
    chips: []RigChip = &.{},

    pub fn deinit(self: *LiveRig, a: std.mem.Allocator) void {
        if (self.chips.len > 0) a.free(self.chips);
        self.chips = &.{};
    }
};

/// A SID-Wizard module that plays beside an .it. The IT player calls it from its own ticks, so
/// both keep the same time. `render` runs while the song stands still, too, and takes a reset
/// then: a stop has to silence the chip at once.
pub const CoPlay = struct {
    sw: *swplayer.SwPlayer,
    engine: *sid_eng.SidEngine,
    /// The project's SID TIMING is TIGHT: the whole tune runs one tick ahead, so that its tones,
    /// which begin after a silent tick, are heard on the row. Read at a start.
    tight: ?*const std.atomic.Value(bool) = null,
    /// How this start took it, and has nothing played since?
    ahead: bool = false,
    fresh: bool = false,
    /// A tune that is a tick ahead tells its events a tick later, when they are heard. They wait
    /// in `held`, each with the call it was made in. `ring` is null while the first pre-roll runs.
    ring: ?*pl.Player = null,
    calls: u32 = 0,
    held: [4 * swmod.MAX_TRACKS]Held = undefined,
    n_held: usize = 0,
    /// The tune somewhere in the middle, for a start there (`Engine.playBoth`).
    middle: ?*Middle = null,

    const Held = struct { call: u32, ev: swplayer.Ev };

    /// The tune as it stands after some of the song: made unheard by the thread that asks, taken
    /// over by the render thread at the .it's first tick.
    pub const Middle = struct {
        state: std.atomic.Value(u8) = std.atomic.Value(u8).init(empty),
        sw: swplayer.SwPlayer,
        chips: Chips = .{},
        ahead: bool = false,
        calls: u32 = 0,
        held: [4 * swmod.MAX_TRACKS]Held = undefined,
        n_held: usize = 0,
        /// Set when this track begins a phrase: the phrase's line in its list.
        began: ?u8 = null,
        watch: u8 = 0,
        /// What the .it's channels have been left with, null when the song never gets there.
        left: ?pl.Player.Lefts = null,

        const empty = 0;
        const ready = 1;
        const taking = 2;

        /// What a chip has been told, instead of a chip.
        const Chips = struct {
            regs: [sidrig.MAX_SIDS][25]u8 = @splat(@splat(0)),
            pub fn write(self: *Chips, idx: usize, addr: u8, val: u8) void {
                if (idx < self.regs.len and addr < 25) self.regs[idx][addr] = val;
            }
        };

        /// Before a new one is made: the last one is taken, or nobody wants it any more.
        pub fn claim(self: *Middle) void {
            while (self.state.cmpxchgWeak(ready, empty, .acq_rel, .acquire)) |now| {
                if (now == empty) return;
                std.atomic.spinLoopHint(); // the render thread copies it: microseconds
            }
        }

        /// From the top, through the pre-roll, to where the .it's first tick would call it.
        fn begin(self: *Middle, module: *const swmod.SwModule, subtune: u8, tight: bool) void {
            self.sw = swplayer.SwPlayer.init(module, subtune);
            self.sw.playing.store(true, .monotonic);
            self.sw.event_fn = hear;
            self.sw.event_ctx = self;
            self.chips = .{};
            self.ahead = tight;
            self.calls = 0;
            self.n_held = 0;
            self.began = null;
            for (0..(3 + @as(u32, @intFromBool(tight))) * module.header.fspeed - 1) |_| {
                self.forget();
                self.sw.callUngated(&self.chips);
            }
        }

        /// One tick of the .it.
        fn tick(self: *Middle) void {
            for (0..self.sw.module.header.fspeed) |_| {
                self.forget();
                self.sw.playerCall(&self.chips);
            }
        }

        /// A tune a tick ahead tells its events a tick later: only the last tick's are still to come.
        fn forget(self: *Middle) void {
            self.calls +%= 1;
            var k: usize = 0;
            while (k < self.n_held and self.calls -% self.held[k].call >= self.sw.module.header.fspeed) k += 1;
            std.mem.copyForwards(Held, self.held[0 .. self.n_held - k], self.held[k..self.n_held]);
            self.n_held -= k;
        }
        fn hear(ctx: *anyopaque, ev: swplayer.Ev) void {
            const self: *Middle = @ptrCast(@alignCast(ctx));
            if (ev.kind == .row and ev.row == 0 and ev.track == self.watch) self.began = ev.seq;
            if (!self.ahead or self.n_held == self.held.len) return;
            self.held[self.n_held] = .{ .call = self.calls, .ev = ev };
            self.n_held += 1;
        }
    };

    /// The .it starts in the middle, and so does the tune: before the first tick.
    fn takeMiddle(ctx: *anyopaque, p: *pl.Player) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        const m = self.middle orelse return;
        if (m.state.cmpxchgStrong(Middle.ready, Middle.taking, .acq_rel, .acquire) != null) return;
        defer m.state.store(Middle.empty, .release);
        if (m.left) |*l| p.takeLeft(l);
        swplayer.silence(self.sw, self.engine);
        self.sw.takeOver(&m.sw);
        self.ahead = m.ahead;
        self.fresh = false;
        self.calls = m.calls;
        self.n_held = m.n_held;
        @memcpy(self.held[0..m.n_held], m.held[0..m.n_held]);
        // What the chips have been told by now, the gates last: a note that is held begins again.
        for (0..self.sw.n_chips) |c| {
            for (0..25) |r| if (r != 4 and r != 11 and r != 18) self.engine.write(c, @intCast(r), m.chips.regs[c][r]);
            for ([_]u8{ 4, 11, 18 }) |r| self.engine.write(c, r, m.chips.regs[c][r]);
        }
    }

    pub fn call(ctx: *anyopaque) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        self.drainReset();
        // the switch was turned after the pre-roll, and nothing has played yet
        if (self.fresh and self.ahead != self.isTight()) self.startOver();
        self.fresh = false;
        if (self.sw.pattern_request.load(.acquire)) self.startLoop();
        // The .it has ended and rings out: the tune knows no end, so its notes are let go here.
        if (self.ring) |p| if (p.end_tail > 0 and p.tail_left != null) self.sw.releaseAll();
        self.tellHeld();
        self.sw.playerCall(self.engine);
    }
    pub fn render(ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        self.drainReset();
        // the .it's global and mixing volume count for the tune as well
        self.engine.renderAt(out, taps, level);
    }
    fn drainReset(self: *CoPlay) void {
        if (self.sw.reset_request.swap(false, .acq_rel)) self.startOver();
    }
    fn startOver(self: *CoPlay) void {
        self.sw.setSubtune(self.sw.subtune);
        // on every chip the module has, or a note would be held for good
        swplayer.silence(self.sw, self.engine);
        self.leadRoll();
    }
    /// One pattern of every track, over and over. With TIGHT it gets the whole pre-roll, and the
    /// first call in there takes the request. Without, none: it is two ticks behind the .it.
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
    /// SID-Wizard begins a note two ticks after its row: the chip needs them for a clean start.
    /// So the tune is called for two ticks before the .it begins, on a silent chip, and then its
    /// notes fall on the .it's rows.
    ///
    /// A tune may ask for `fspeed` calls a tick, and the last of each group is the full one. The
    /// pre-roll stops one call short of the third group, so that the next call, on the .it's
    /// first tick, is a full one. TIGHT: a tick more.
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

    /// An event of the tune's: into the ring now, or a tick later.
    fn swEvent(ctx: *anyopaque, ev: swplayer.Ev) void {
        const self: *CoPlay = @ptrCast(@alignCast(ctx));
        if (!self.ahead) return self.tell(ev);
        if (self.n_held == self.held.len) return; // a tick never has more
        self.held[self.n_held] = .{ .call = self.calls, .ev = ev };
        self.n_held += 1;
    }
    /// A call begins: what happened a tick before it is told now.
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
    p.place_fn = CoPlay.takeMiddle;
    p.swm_fspeed = fspeed;
    p.sid_render_fn = CoPlay.render;
    p.sid_render_ctx = cp;
    // the tune's rows, in the .it's time
    cp.sw.event_fn = CoPlay.swEvent;
    cp.sw.event_ctx = cp;
    cp.leadRoll();
    cp.ring = p; // from here on: the first pre-roll tells nothing
}

/// Gives the IT player the chips of a song's rig: for each one that is on a SID, a driver and
/// the columns it plays. A chip keeps its number when another one is off. All chips share the
/// SID instruments.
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
        // how this project samples its chips, live and in an export alike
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
            // its notes and effects, for the event ring
            .event_fn = pl.Player.sdEvent,
            .event_ctx = p,
            .event_idx = @intCast(ci),
            .sid_amount = @intCast(n), // SID-Wizard's tables differ with the number of chips
            // read while it plays, so that an edit is heard
            .chords_src = chords_src,
            .chord_bases_src = chord_bases_src,
        };
        for (&rc.hybrid.chip.voices) |*v| v.sid_amount = @intCast(n);
        engine.pan[ci].store(c.pan, .monotonic);
        p.sids[ci] = &rc.hybrid;
        p.sid_voice_chan[ci] = c.chans;
    }
    p.sid_mask = r.sdMask();
    p.sid_render_fn = HybridWiring.render;
    p.sid_render_ctx = engine;
    // the voices the project has muted: `publishMasks` adds the rest
    engine.gate_mask.store(sid_mute, .release);
}

/// Gives a SID-Wizard module the chips it names: two for an .sws, three for an .swt, four for an
/// .swq. The module cannot say which model they are and where they stand in the stereo picture,
/// so that comes from the rig, or is `model` and the middle.
pub fn addSwmSids(
    engine: *sid_eng.SidEngine,
    sm: *const swmod.SwModule,
    model: sid_eng.Model,
    chips: ?*const sidrig.Rig,
) !void {
    for (0..sm.chips()) |c| {
        var m = model;
        var pan: i8 = 0;
        // without a rig, as in `duet --render tune.swm`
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

// ------------------------------------------------------ a part of the song

/// One channel strip alone, for an export into stems: a column of samples, a whole chip (its
/// voices share a filter), or a synth's column.
pub const Solo = union(enum) {
    chan: u8,
    chip: u8,
    /// a DUST column, 0..3
    syn: u8,
    /// a DUSK column, 0..7
    dusk: u8,
};

/// A block of one pattern, for an export of a selection: rows `row0` to `row1`, both counted in,
/// and everything muted that is outside the columns. It needs an IT module.
pub const BlockScope = struct {
    pattern: u16,
    row0: u16,
    row1: u16,
    /// 0 = cut at the end of the last row, else let it ring for this many frames.
    tail_frames: u64 = 0,
    /// The columns of samples to mute, a bit each. A SID column is muted in `gate`, not here.
    glance: u64 = 0,
    /// The SID voices to mute, bit chip * 3 + voice.
    gate: u16 = 0,
    /// The DUST columns to mute, bits 0..3.
    dust: u8 = 0,
    /// The DUSK columns to mute, bits 0..7.
    dusk: u8 = 0,
};

/// The masks for a selection of the columns `lo` to `hi`, both counted in: what is outside is
/// muted. Without a rig the chips are a SID-Wizard module's, which has no columns here, and all
/// of them are muted. The rows are for the caller to fill in.
pub fn bounceMasks(r: ?sidrig.Rig, lo: usize, hi: usize) BlockScope {
    var sc = BlockScope{ .pattern = 0, .row0 = 0, .row1 = 0 };
    const sd: u64 = if (r) |rg| rg.sdMask() else 0;
    var glance: u64 = 0;
    for (0..sidrig.MAX_CHANNELS) |c| {
        if (c < lo or c > hi) glance |= @as(u64, 1) << @intCast(c);
    }
    // the SID columns: see `gate`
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

// -------------------------------------------------------- making an Engine

/// How often a song plays. `.once` ends when it comes to a row it has already played (with a
/// pattern loop's count in the same place), `.times` lets it pass that n times. A SID-Wizard
/// module that plays alone ends when all its tracks have stopped, whatever this says.
pub const Loop = union(enum) {
    forever,
    once,
    times: u16,

    /// As the player takes it: 0 or 1, and the count above that.
    fn word(self: Loop) u32 {
        return switch (self) {
            .forever => 0,
            .once => 1,
            .times => |n| 1 | (@as(u32, n) << 8),
        };
    }
};

pub const Opts = struct {
    sample_rate: u32,
    loop: Loop = .once,
    /// Somebody plays notes by hand (`noteOn`): there is a SID chip from the start, also when the
    /// song has none, and it is kept. Without this an Engine builds only what the song needs.
    jam: bool = false,
    /// The send effects: delay, reverb, chorus and drive, about 1.2 MB of buffers. Without them the
    /// sends of a song go nowhere, and the rest sounds the same. `build` looks at this each time,
    /// so it can be changed before a `rebuild`. It is also what happens when there is no memory
    /// for them.
    send_fx: bool = true,
};

/// Mute and solo, as somebody sets them while the song plays. They are not saved, except
/// `sid_mute`, which comes from the project and is in here because a SID voice has one mute.
/// `publishMasks` makes the masks for the render thread out of them, and nothing else does.
pub const Glances = struct {
    it_sum_mute: bool = false,
    chip_mute: [sidrig.MAX_SIDS]bool = @splat(false),
    dust_mute: [sidrig.MAX_DUST]bool = @splat(false),
    dusk_mute: [sidrig.MAX_DUSK]bool = @splat(false),
    /// columns, a bit each
    solo_chans: u64 = 0,
    it_sum_solo: bool = false,
    chip_solo: [sidrig.MAX_SIDS]bool = @splat(false),
    dust_solo: [sidrig.MAX_DUST]bool = @splat(false),
    dusk_solo: [sidrig.MAX_DUSK]bool = @splat(false),
    /// SID voices, bit chip * 3 + voice: the tracks of a SID-Wizard module have no column
    solo_voices: u16 = 0,
    /// the SID voices the project has muted, the same bits
    sid_mute: u16 = 0,
    /// what comes back from the send effects, a bit for each
    fx_solo: u4 = 0,
    fx_mute: u4 = 0,
    /// Muted columns and SID voices. DUET itself leaves these alone: it mutes a column in the
    /// module, where a save keeps it.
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

/// Where the song stands: the .it, or track 0 of a SID-Wizard module that plays alone (`order` is
/// then the place in that track's list, and `pattern` counts from 1).
pub const Position = struct {
    order: u16 = 0,
    pattern: u16 = 0,
    row: u16 = 0,
    tick: u8 = 0,
    speed: u8 = 0,
    tempo: u8 = 0,
    /// what this Engine has rendered since it was made; nothing sets it back
    frames: u64 = 0,
    playing: bool = false,
    paused: bool = false,
    ended: bool = false,
};

/// A note played by hand. Samples and synths: C-5 = 61. `ins` = an instrument from 1, or
/// `player.JAM_RAW_SAMPLE` | a sample. `patch` = a patch from 1, 0 = the one the column has. For
/// SID-Wizard (`sw`): C-1 = 1, and `ins` counts from 0, first the song's own instruments and
/// then the module's. That one needs `Opts.jam`, and is dropped while a song plays that has SID
/// chips of its own.
pub const Jam = union(enum) {
    pcm: struct { note: u8, ins: u8 },
    sw: struct { note: u8, ins: usize },
    dust: struct { slot: u8, note: u8, patch: u8 = 0 },
    dusk: struct { slot: u8, note: u8, patch: u8 = 0 },
};

/// What to mute or solo: a column, all samples, a chip, a synth's column, one voice of a chip
/// (chip * 3 + voice), or what comes back from a send effect.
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

    /// What it plays. It has to live as long as the Engine is built over it.
    song: *const song_mod.Song,
    glances: Glances,

    /// The SID chips, and the clock that calls SID-Wizard's driver.
    sid: sid_eng.SidEngine,
    /// False = `opts.jam` asked for a chip and reSID refused, so there is no SID at all.
    sid_ok: bool = true,
    /// What the SID's clock calls: notes played by hand, or a SID-Wizard module.
    sw_rig: swrig.SidRig = .{},
    player: ?*pl.Player = null,
    /// Finds the end of the song: which rows have been played. About 150 KB, made once.
    vmap: ?*pl.VisitedMap = null,
    sw_player: ?*swplayer.SwPlayer = null,
    coplay: ?*CoPlay = null,
    live: LiveRig = .{},
    /// The project's SID TIMING, for the render thread.
    tight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The columns that hold no samples, a bit each, for the player.
    no_samples: atomic64.Value(u64) = atomic64.Value(u64).init(0),
    /// DUST's chips. Made when the first DUST column is switched on, and kept. Null when there is
    /// no memory for it: then DUST is silent and the rest plays.
    dust: ?*dustrack.DustRack = null,
    /// DUSK, the same way. `build` makes its wavetables, because nobody reads them then.
    dusk: ?*duskrack.DuskRack = null,
    /// The send effects, made once. Null without `opts.send_fx`, or when there is no memory. A
    /// song that sends nothing sounds the same to the bit with and without them.
    fx: ?*fxm.FxRack = null,
    master: dsp.MasterChain = .{},
    /// What the pattern's own effects have written over the sends of the mixer. Never saved.
    auto: fxm.Auto = .{},
    /// The finished sound, and one source of your choice, for whoever draws it.
    tap: tapm.Feed = .{},
    /// How many frames have been rendered since `create`, also stopped and paused. The events
    /// count in it.
    frames: atomic64.Value(u64) = atomic64.Value(u64).init(0),
    /// Everything stands still, and goes on where it was.
    paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// After a stop: the delay, the reverb and the filters forget what they hold, at the start of
    /// the next `render`. Else they would ring on for seconds.
    flush_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Rows, notes, effects and markers, with their frames. One other thread takes them out.
    events: events.Ring = .{},

    /// Makes an Engine and builds everything for `song`.
    pub fn create(gpa: std.mem.Allocator, song: *const song_mod.Song, glances: Glances, opts: Opts) !*Engine {
        const self = try gpa.create(Engine);
        self.initFields(gpa, song, glances, opts);
        errdefer self.destroy();
        if (opts.jam) {
            // the keyboard's chip: it stays, whatever is loaded later
            _ = self.sid.addSid(
                song.sid_model,
                @enumFromInt(@intFromEnum(song.rig.quality)),
            ) catch {
                self.sid_ok = false;
            };
        }
        // always, not only for `.once`: `setLoop` may ask for an end while the song plays
        self.vmap = try gpa.create(pl.VisitedMap);
        try self.build(song, glances);
        return self;
    }

    /// The fields in place (inplace.zig): they are 280 KB.
    fn initFields(self: *Engine, gpa: std.mem.Allocator, song: *const song_mod.Song, glances: Glances, opts: Opts) void {
        inplace.init(self, .{
            .gpa = gpa,
            .opts = opts,
            .song = song,
            .glances = glances,
            .sid = undefined, // in the next line
        });
        self.sid.init(opts.sample_rate);
    }

    /// Frees everything. Not while rendering. The chips are not silenced first: that would be a
    /// register write, and whoever listens to those may be gone already.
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

    /// Puts everything together for `song`. Not while rendering, and only on a new Engine or
    /// after a `teardown`. `glances` is what is muted right now: a mute survives a rebuild.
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
            // a row that comes again ends the song
            if (self.vmap) |vm| p.wireVisited(vm);

            p.wireRoom(&song.room, &song.room_gen);
            p.wireAuto(&self.auto);
            p.wireProbe(&self.tap.probe);
            // the events, and the markers among them
            p.events = &self.events;
            p.markers = &song.markers;
            p.n_markers = &song.n_markers;
            p.tight = &self.tight;
            p.no_samples = &self.no_samples;
        }
        // The keyboard reads the song's instruments themselves, never a copy: an edit has to be
        // heard on the next key.
        sw_rig.jam.pool = song.swi_pool.insts;
        sw_rig.jam.bank = if (song.sw_module) |sm| sm.instruments else &.{};
        // and its chords, the module's when there is one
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
            if (song.module == null) sw_rig.song = p;
            // every chip of the module, the first one, too: it may be there already, and not be
            // what the rig says
            if (self.sid_ok) try addSwmSids(sid, sm, song.sid_model, rig);
        }
        // SID columns in an .it. Whether a chip is on is the only question here, not whether there
        // are instruments yet: one can be made while the song plays, and has to be heard. Beside a
        // SID-Wizard module the chips are the module's.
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
            if (self.opts.jam) sid.setLane(swrig.LANE_JAM, 50.0); // the keyboard, 50 times a second
            if (self.sw_player) |sp| {
                if (song.module != null) {
                    // beside an .it: the IT player calls it from its ticks
                    const cp = try a.create(CoPlay);
                    cp.* = .{ .sw = sp, .engine = sid, .tight = &self.tight };
                    self.coplay = cp;
                    cp.middle = try a.create(CoPlay.Middle);
                    cp.middle.?.* = .{ .sw = undefined };
                    wireCoPlay(self.player.?, cp, song.sw_module.?.header.fspeed);
                    sw_rig.it_playing = &self.player.?.playing;
                    sw_rig.setMode(.hybrid);
                } else {
                    // alone: `fspeed` calls in each fiftieth of a second
                    sid.setLane(
                        swrig.LANE_SONG,
                        50.0 * @as(f64, @floatFromInt(song.sw_module.?.header.fspeed)),
                    );
                    sw_rig.setMode(.song);
                    // its rows, in the SID clock's time
                    sp.event_fn = Engine.swEventLane;
                    sp.event_ctx = self;
                }
                sid.enabled.store(true, .release);
            }
            // nothing else needs the chip: the keyboard may have it
            if (self.opts.jam and sw_rig.getMode() == .off and sw_rig.jam.count() > 0) {
                sw_rig.setMode(.jam);
                sid.enabled.store(true, .release);
            }
            sid.frame_ctx = sw_rig;
            sid.frame_fn = swrig.SidRig.frameFn;
        }
        try self.wireDust();
        // this makes DUSK's wavetables, too: nobody reads them now
        try self.wireDusk();
        // everything gets the same mixer settings and says itself when they have changed
        sid.wireRoom(&song.room, &song.room_gen);
        sid.wireAuto(&self.auto);
        sid.wireProbe(&self.tap.probe);
        self.master.wire(&song.room, &song.room_gen, rate);
        // The send effects: made once, and set up again for each new player, because the delay
        // counts its rows. Without the memory for them the sends stay silent.
        if (self.opts.send_fx) {
            if (self.fx == null) {
                if (a.create(fxm.FxRack)) |rack| {
                    rack.init();
                    self.fx = rack;
                } else |_| {}
            }
        } else if (self.fx) |f| {
            // switched off since the last build. Nothing points at them any more: `unwire` freed
            // the player, and the new one has not been given them.
            a.destroy(f);
            self.fx = null;
        }
        if (self.fx) |rack| {
            rack.wire(&song.room, &song.room_gen, rate);
            rack.clock = if (self.player) |p| &p.snapshot else null;
            if (self.player) |p| p.wireFx(rack);
        }
        // The new player and synths know nothing of what is muted. Tell them now.
        self.publishMasks();
        // And the chips at once: the first tick's notes come before the first look at the mask,
        // and a muted voice would sing for a moment.
        if (self.sid_ok) sid.applyGateMask();
    }

    // ---------------------------------------- an edit while the song plays
    //
    // The arrays of a song never move, so it may be edited while an Engine plays it, as long as no
    // `render` runs meanwhile (in the programs that is src/app/gate.zig):
    //
    //     was.take(song);  <the edit>;  engine.edited(&was, moved);
    //
    // The next `render` goes on from the very sample. `edited` ends what rings on a sample that is
    // another one now, softly, and gives a synth's column the patch the rig names. DUSK's
    // wavetables are a copy of the samples and come after it (`staleFrames`).

    /// What the song was before the edit, as far as `edited` wants to know.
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

    /// The edit has swapped two slots. `cells` = the numbers in the patterns as well.
    pub const Moved = struct {
        list: enum { sample, instrument, swi, swm_inst, dust, dusk },
        a: u8,
        b: u8,
        cells: bool,
    };

    /// After an edit, see above. Between two renders.
    pub fn edited(self: *Engine, was: *Before, moved: ?Moved) void {
        if (moved) |x| self.renumber(was, x);
        const p = self.player orelse return;
        for (p.mod.samples[0..@min(p.mod.samples.len, was.n)], was.samples[0..was.n]) |*now, *old| {
            const same = now.data.ptr == old.data.ptr and now.data.len == old.data.len and
                now.length == old.length and now.channels == old.channels;
            if (!same) p.replaced(now, old);
        }
        // after a swap a column's patch went along
        if (moved == null) {
            if (self.dust) |d| for (&d.slots, &was.dust, &self.song.rig.dust) |*sl, old, *now| {
                if (now.patch == old) continue;
                sl.home = now.patch;
                sl.goHome();
            };
            if (self.dusk) |d| for (&d.slots, &was.dusk, &self.song.rig.dusk) |*sl, old, *now| {
                if (now.patch == old) continue;
                sl.home = now.patch;
                sl.goHome();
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

    /// The DUSK patches whose wavetable is out of date, a bit each: another sample or frame length,
    /// or the sample itself was edited. While it renders, too, as `makeFrames`.
    pub fn staleFrames(self: *const Engine) u32 {
        const d = self.dusk orelse return 0;
        return d.stale(&self.song.dusk_bank, if (self.song.module) |m| m.samples else &.{});
    }

    pub const Frames = duskrack.DuskRack.Made;

    pub fn makeFrames(self: *Engine, out: *Frames, which: u32) void {
        if (self.dusk) |d| d.make(out, which, &self.song.dusk_bank, if (self.song.module) |m| m.samples else &.{});
    }

    /// Puts them in. Between two renders, as `edited`.
    pub fn takeFrames(self: *Engine, made: *Frames) void {
        if (self.dusk) |d| d.take(made);
    }

    /// Undoes `build`, for the next one. Not while rendering. The song is not touched. The synths,
    /// the send effects and the keyboard's chip stay.
    pub fn teardown(self: *Engine) void {
        self.unwire(true);
    }

    /// `silence` = every chip and synth is reset, or a held note would sound on in the next song.
    /// Not on the way to `destroy`.
    fn unwire(self: *Engine, silence: bool) void {
        const a = self.gpa;
        const sw_rig = &self.sw_rig;
        const sid = &self.sid;
        // it points into the player, which is freed below
        if (self.fx) |rack| rack.clock = null;
        sw_rig.jam.pushAllOff();
        // The keyboard outlives this, and its sounding voices point at instruments that may be
        // freed now. So it is reset before anything else in the next frame.
        sw_rig.jam.reset_request.store(true, .release);
        sw_rig.song = null;
        sw_rig.it_playing = null;
        sw_rig.jam.pool = &.{};
        sw_rig.jam.bank = &.{};
        // these may point into a module that is about to go
        sw_rig.jam.chords_src = null;
        sw_rig.jam.chord_bases_src = null;
        sw_rig.setMode(.off);
        // the synths stay, and are silent until the next `build`
        if (self.dust) |d| {
            d.enabled.store(false, .release);
            if (silence) d.resetAll();
        }
        if (self.dusk) |d| {
            d.enabled.store(false, .release);
            if (silence) d.resetAll();
        }
        if (self.sid_ok and silence) sid.resetAll();
        sid.enabled.store(false, .release);
        if (self.coplay) |cp| {
            if (cp.middle) |m| a.destroy(m);
            a.destroy(cp);
        }
        self.coplay = null;
        self.live.deinit(a);
        // The chips go, so that the next song does not pay for them. Not the keyboard's.
        if (self.sid_ok) for (0..sidrig.MAX_SIDS) |i| {
            if (i == 0 and self.opts.jam) continue;
            sid.clearSid(i);
        };
        if (self.sw_player) |p| a.destroy(p);
        self.sw_player = null;
        if (self.player) |p| a.destroy(p);
        self.player = null;
    }

    /// `teardown` and `build` for the same song, after a change in it that needs one: a chip
    /// switched on or off, another tune. Not while rendering.
    pub fn rebuild(self: *Engine) !void {
        self.teardown();
        self.build(self.song, self.glances) catch |e| {
            self.teardown();
            return e;
        };
    }

    /// Switches the DUST columns on that the rig has on, and the others off.
    fn wireDust(self: *Engine) !void {
        const rig = &self.song.rig;
        const want = rig.dustCount() > 0;
        if (want and self.dust == null) {
            const r = self.gpa.create(dustrack.DustRack) catch return;
            r.init(self.opts.sample_rate);
            r.useAllocator(self.gpa); // for DUST's FM
            self.dust = r;
        }
        const rack = self.dust orelse return;
        // the mixer: DUST sees for itself when its settings change
        rack.wireRoom(&self.song.room, &self.song.room_gen);
        rack.wireAuto(&self.auto);
        rack.wireProbe(&self.tap.probe);
        for (0..sidrig.MAX_DUST) |s| {
            if (rig.dust[s].on) {
                rack.arm(
                    s,
                    &self.song.dust_bank,
                    rig.dust[s].patch,
                    rig.dust[s].model,
                    rig.quality,
                ) catch rack.park(s);
                // for the event ring. `arm` makes the slot new, so this comes after it.
                if (self.player) |p| {
                    rack.slots[s].event_fn = pl.Player.dustEvent;
                    rack.slots[s].event_ctx = p;
                    rack.slots[s].event_slot = @intCast(s);
                }
            } else rack.park(s);
        }
        rack.enabled.store(rack.anyOn(), .release);
        // the player drives the slots, and gets their sound within its ticks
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

    /// The same for DUSK, and its wavetables are made new.
    fn wireDusk(self: *Engine) !void {
        const rig = &self.song.rig;
        const want = rig.duskCount() > 0;
        if (want and self.dusk == null) {
            const r = self.gpa.create(duskrack.DuskRack) catch return;
            r.init(self.opts.sample_rate, self.gpa);
            self.dusk = r;
        }
        const rack = self.dusk orelse return;
        rack.wireRoom(&self.song.room, &self.song.room_gen);
        rack.wireAuto(&self.auto);
        rack.wireProbe(&self.tap.probe);
        // from the song's samples; without a module there is still the built-in table
        rack.buildSets(
            &self.song.dusk_bank,
            if (self.song.module) |m| m.samples else &.{},
        );
        for (0..sidrig.MAX_DUSK) |s| {
            if (rig.dusk[s].on) {
                rack.arm(s, &self.song.dusk_bank, rig.dusk[s].patch) catch rack.park(s);
                if (self.player) |p| {
                    rack.slots[s].event_fn = pl.Player.duskEvent;
                    rack.slots[s].event_ctx = p;
                    rack.slots[s].event_slot = @intCast(s);
                }
            } else rack.park(s);
        }
        rack.enabled.store(rack.anyOn(), .release);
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

    /// Does the IT player drive SID chips?
    pub fn hybridOn(self: *const Engine) bool {
        return self.live.chips.len > 0;
    }

    /// The events of a SID-Wizard module that plays alone.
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

    // ---------------------------------------------------------- play and stop

    /// Plays from where it stands: a new Engine from the top, after `setScope` from its block.
    pub fn start(self: *Engine) void {
        if (self.player) |p| p.playing.store(true, .release);
        if (self.sw_player) |sp| sp.playing.store(true, .release);
    }

    /// Has the song ended? Not any more, once `play`, `seek` or the like have been called: they
    /// count from the next `render` on, and a program that asks here before each one would never
    /// make it. With nothing to play it has ended.
    pub fn ended(self: *const Engine) bool {
        if (self.player) |p| return p.ended and !p.restartPending();
        if (self.sw_player) |sp| return sp.ended() and !sp.reset_request.load(.acquire) and
            !sp.seq_request.load(.acquire);
        return true;
    }

    /// How many frames the IT player has made since it last started. 0 without one.
    pub fn framesMixed(self: *const Engine) u64 {
        return if (self.player) |p| p.frames_done else 0;
    }

    /// Lets the song ring for this long after its end. For a new Engine that plays `.once`, before
    /// its first `render`. A SID-Wizard module that plays alone has no end, and no tail.
    pub fn setEndTail(self: *Engine, frames: u64) void {
        if (self.player) |p| p.end_tail = frames;
    }

    /// In which frame (as `framesMixed` counts) the rows ended. Null until then.
    pub fn tailFrom(self: *const Engine) ?u64 {
        return if (self.player) |p| p.tail_from else null;
    }


    /// From the top.
    pub fn play(self: *Engine) void {
        if (self.player) |p| {
            p.order_request.store(0, .release); // an older key's
            p.reset_request.store(true, .release);
            p.playing.store(true, .release);
        }
        if (self.sw_player) |sp| {
            sp.reset_request.store(true, .release);
            sp.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// From where it stands, or from the top when the song has ended. (`resume` is a word of
    /// Zig's.)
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

    /// From a place in the .it's order list, and a row in there. A `+++` at that place is skipped,
    /// a `---` ends the song. A SID-Wizard module beside it starts from its top, and so does one
    /// that plays alone (that one has `playSwFrom`).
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

    /// A line of a co-play's lists: a row of the .it, or an entry in the list of one of the tune's
    /// tracks.
    pub const Line = union(enum) { it: struct { order: u16, row: u16 = 0 }, tune: struct { subtune: u8 = 0, track: u8, pos: u8 } };

    /// Where both halves of a co-play start.
    pub const Both = struct {
        order: u16,
        row: u16,
        /// of the track that was asked for, or the first
        pos: u8,
        sw_row: u8,
        /// The song never gets to this row of the .it: that half plays alone.
        alone: bool = false,
    };

    /// A co-play from a line of one of its lists: the other half begins where it would be, had one
    /// called `play` and waited, the first time the song gets there. It walks through both halves
    /// unheard, so it takes a moment. Null = the tune never gets to that line, or there is no
    /// co-play, and nothing has started. Any thread but the render thread.
    pub fn playBoth(self: *Engine, from: Line) !?Both {
        const cp = self.coplay orelse return null;
        const mid = cp.middle orelse return null;
        const m = self.song.module orelse return null;
        const module = self.song.sw_module orelse return null;
        const tight = self.tight.load(.monotonic);
        const subtune = self.song.subtune;
        const live = self.player.?;
        // A key that nobody has taken yet is not wanted any more, and must not take half of this
        // start or come after it. The walk reads an edited tempo by itself.
        live.order_request.store(0, .release);
        live.pattern_request.store(0, .release);
        live.reset_request.store(false, .release);
        mid.claim();
        inline for (.{ "reset_request", "seq_request", "pattern_request", "tempo_pair_dirty", "tempo_progs_dirty" }) |f|
            @field(cp.sw, f).store(false, .release);

        var at: pl.Player.Place = undefined;
        var alone = false;
        var track: usize = 0;
        const dry = try self.gpa.create(pl.Player);
        defer self.gpa.destroy(dry);
        dry.init(m, self.opts.sample_rate);
        dry.dust_mask = self.song.rig.dustMask();
        dry.dusk_mask = self.song.rig.duskMask();
        dry.no_samples = &self.no_samples;
        var left: pl.Player.Lefts = undefined;
        switch (from) {
            .it => |line| {
                const seen = try self.gpa.create(pl.VisitedMap);
                defer self.gpa.destroy(seen);
                dry.wireVisited(seen);
                dry.loop_song = false;
                // where the player goes from there: over a `+++` and a number that is no pattern,
                // and from the end to the top
                var order = line.order;
                for (0..m.orders.len + 1) |_| {
                    if (order >= m.orders.len or m.orders[order] == 0xFF) {
                        order = 0;
                    } else if (m.orders[order] >= m.patternSpan()) {
                        order += 1;
                    } else break;
                }
                at = dry.walkTo(order, line.row, &left) orelse at: {
                    alone = true;
                    break :at .{ .order = order, .row = line.row, .tick = 0, .speed = @intCast(m.speed), .tempo = @intCast(m.tempo), .global_vol = @intCast(m.global_vol) };
                };
            },
            .tune => |line| {
                track = line.track;
                if (track >= module.tracks()) return null;
                mid.watch = line.track;
                mid.begin(module, subtune, tight);
                const list = @as(usize, line.subtune) * module.tracks() + track;
                if (list >= module.sequences.len) return null;
                const entries = module.sequences[list];
                // below the end of a list its last line counts
                var want: usize = 0;
                while (want < line.pos and want < entries.len and entries[want] < 0xFE) want += 1;
                // Each time the track begins a phrase: has it come over the line on its way there?
                // It has not always stood on it: the line may set a volume, or jump. For half an
                // hour, a list has 119 lines at most and goes round when it is through.
                var on = mid.sw.tracks[track].seq_idx; // a jump may lead into another subtune's list
                var next: usize = 0;
                const found: ?u32 = for (0..90_000) |n| {
                    if (mid.began) |at_line| {
                        mid.began = null;
                        const now = mid.sw.tracks[track].seq_idx;
                        const hit = (on == list and comesOver(entries, next, want)) or
                            (now != on and now == list and comesOver(entries, 0, want));
                        if (hit) break @intCast(if (n == 0) 0 else n - 1 + @intFromBool(tight));
                        on = now;
                        next = @as(usize, at_line) + 1;
                    }
                    mid.tick();
                } else null;
                dry.loop_song = true;
                at = dry.walkFor(found orelse return null, &left) orelse return null;
            },
        }
        mid.left = if (alone) null else left;
        // a tune that stays silent begins no note in the pre-roll
        mid.begin(module, subtune, tight and !alone);
        if (alone) mid.sw.released = true else for (0..at.tick) |_| mid.tick();
        var both = Both{ .order = at.order, .row = at.row, .pos = 0, .sw_row = 0, .alone = alone };
        {
            // the row one hears first is the next call's: look at a copy
            var next = mid.sw;
            next.event_fn = null;
            var deaf = CoPlay.Middle.Chips{};
            if (!alone) for (0..module.header.fspeed) |_| next.playerCall(&deaf);
            both.pos = next.tracks[track].ui_seq;
            both.sw_row = next.tracks[track].ui_row;
        }
        mid.state.store(CoPlay.Middle.ready, .release);
        live.place_state.store(at.pack(), .release);
        live.order_request.store((@as(u32, at.order) + 1) | (@as(u32, at.row) << 16), .release);
        live.playing.store(true, .release);
        cp.sw.playing.store(true, .release);
        self.paused.store(false, .release);
        return both;
    }

    /// Does a track that goes on at line `from` of its list come over `line` before its next
    /// phrase? As `SwPlayer.advanceSequence` walks it: a setting goes on to the next line, `FF n`
    /// goes on at line n, and a setting right before an `FF` plays the last phrase again.
    fn comesOver(entries: []const u8, from: usize, line: usize) bool {
        var at = from;
        for (0..entries.len + 1) |_| {
            if (at == line) return true;
            if (at >= entries.len or entries[at] < 0x80 or entries[at] == 0xFE) return false;
            if (entries[at] != 0xFF) {
                at += 1;
                if (at < entries.len and entries[at] == 0xFF) return false;
            } else if (at + 1 < entries.len and entries[at + 1] < 0x80) {
                at = entries[at + 1];
            } else return false;
        }
        return false;
    }

    /// A SID-Wizard module that plays alone, from place `pos` in every track's list. What the
    /// lists say before that about transposing, volume and tempo counts, as in SID-Wizard. False =
    /// there is none, or there is an .it, whose `playFrom` it follows.
    pub fn playSwFrom(self: *Engine, pos: u8) bool {
        if (self.player != null) return false;
        const sp = self.sw_player orelse return false;
        sp.seq_req = pos;
        sp.seq_request.store(true, .release);
        sp.playing.store(true, .release);
        self.paused.store(false, .release);
        return true;
    }

    /// One pattern of the .it, over and over, the first time from `row`. For the module beside it
    /// call `playSwPatterns`, too: its tracks have patterns of their own.
    pub fn playPattern(self: *Engine, pattern: u16, row: u16) void {
        if (self.player) |p| {
            p.pattern_request.store((@as(u32, pattern) + 1) | (@as(u32, row) << 16), .release);
            p.playing.store(true, .release);
        }
        self.paused.store(false, .release);
    }

    /// One pattern in each track of a SID-Wizard module, over and over, each as long as it is, the
    /// first time from `row`. The numbers count from 1; a track that is not in the list gets
    /// pattern 1. A pattern that is shorter begins where it stands after that many rows.
    pub fn playSwPatterns(self: *Engine, ptns: []const u8, row: u16) void {
        const sp = self.sw_player orelse return;
        sp.pattern_row = @intCast(@min(row, 0xFF));
        for (0..sp.n_tracks) |ti| {
            const n = if (ti < ptns.len) ptns[ti] else 1;
            sp.pattern_req[ti] = @intCast(@min(@max(n, 1), 0x7F));
        }
        sp.pattern_request.store(true, .release);
        sp.playing.store(true, .release);
        self.paused.store(false, .release);
    }

    /// Silence, and the song stays where it is. A SID voice holds a note by itself, and the delay
    /// and the reverb ring on for seconds, so all of it is ended here, notes played by hand, too.
    /// What the pattern's effects did to the sends is forgotten.
    pub fn stop(self: *Engine) void {
        self.auto.clear();
        if (self.player) |p| p.playing.store(false, .release);
        if (self.sw_player) |sp| sp.playing.store(false, .release);
        self.sw_rig.jam.pushAllOff();
        if (self.sid_ok) self.sid.requestSilence();
        if (self.player) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
        if (self.dust) |d| d.requestReset();
        if (self.dusk) |d| d.requestReset();
        self.flush_request.store(true, .release);
        self.paused.store(false, .release);
    }

    /// `stop`, and back to the top.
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
        if (self.sid_ok) self.sid.requestSilence();
        if (self.player) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
        if (self.dust) |d| d.requestReset();
        if (self.dusk) |d| d.requestReset();
        self.flush_request.store(true, .release);
        self.paused.store(false, .release);
    }

    /// The render thread's half of a stop: everything in the mixer that holds sound forgets it.
    /// Before anything is rendered. The settings are read again as well, so that the next start
    /// does not begin with a fade.
    fn flushMixer(self: *Engine) void {
        if (self.fx) |f| f.reset();
        self.master.reset();
        if (self.player) |p| p.flushStrips();
        if (self.sid_ok) self.sid.flushStrips();
        if (self.dust) |d| d.flushStrips();
        if (self.dusk) |d| d.flushStrips();
    }

    /// Everything stands still, notes in the middle of an envelope, too, and `render` gives
    /// silence. `unpause` goes on from there. `play`, `stop` and their like end a pause as well.
    pub fn pause(self: *Engine) void {
        self.paused.store(true, .release);
    }
    pub fn unpause(self: *Engine) void {
        self.paused.store(false, .release);
    }

    /// Goes to a place in the .it's order list, as `playFrom`, and does not start. A song that
    /// plays goes on from there.
    pub fn seek(self: *Engine, order: u16, row: u16) void {
        if (self.player) |p|
            p.order_request.store((@as(u32, order) + 1) | (@as(u32, row) << 16), .release);
    }

    /// Counts from the next `render` on, and for the next `build`.
    pub fn setLoop(self: *Engine, l: Loop) void {
        self.opts.loop = l;
        if (self.player) |p| p.loop_req.store(l.word(), .release);
    }

    /// How long the song is, in frames: it is played once, by an Engine of its own, until it ends
    /// or `cap_frames` is reached. That takes about as long as rendering it, so keep the answer.
    /// (The send effects are left out: they change the sound, never the length.) Exact for an .it;
    /// for a SID-Wizard module that plays alone, up to 1024 frames more. Not on the render thread.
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

    /// Does anything play? An .it that has ended does not. A SID-Wizard module whose tracks have
    /// all stopped still does, until `stop`.
    pub fn isPlaying(self: *const Engine) bool {
        if (self.player) |p| if (p.playing.load(.acquire)) return true;
        if (self.sw_player) |sp| if (sp.playing.load(.acquire)) return true;
        return false;
    }

    /// Where the song stands. For the exact frame at which something happens there are `events`.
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

    // ---------------------------------------- the chips, the keyboard, mutes

    /// Another model or pan for a chip, another model for a DUST column, SID TIMING, or the number
    /// of columns of samples: heard at the next `render`, in the middle of a note. Not for
    /// switching something on or off, which takes a `rebuild`.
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

    /// For `resample` while a sound card plays: with this on, `render` touches no chip. Wait until
    /// one `render` has passed, then change the sampling, then switch it off again. A program
    /// without that problem sets `rig.quality` in the song and calls `rebuild`.
    pub fn hush(self: *Engine, on: bool) void {
        if (self.sid_ok) self.sid.hush.store(on, .release);
        if (self.dust) |d| d.hush.store(on, .release);
    }

    /// Another way of sampling for every chip, DUST's, too. False = reSID refused, and they are
    /// all back to `back`. No `render` may touch a chip meanwhile: see `hush`.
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

    /// The song's global volume from now on, as the effect `Vxx` does it. What a save writes is in
    /// the module, and stays as it is.
    pub fn setGlobalVol(self: *Engine, v: u8) void {
        if (self.player) |p| p.gv_want.store(v, .release);
    }

    /// The chip that only the keyboard needs: awake or at rest. Off also ends its notes.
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

    /// Plays a note as the keyboard does, also while the song stands. False = this Engine has
    /// nothing to play it with.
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

    /// Lets it go. For a synth in every column that plays this note: `slot`, `patch` and `ins`
    /// are not looked at.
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

    /// Lets go every note played by hand. The song plays on.
    pub fn allNotesOff(self: *Engine) void {
        self.sw_rig.jam.pushAllOff();
        if (self.player) |p| p.jamPush(false, pl.JAM_OFF_ALL, 0);
        if (self.dust) |d| for (&d.slots) |*sl| sl.pushAllOff();
        if (self.dusk) |d| for (&d.slots) |*sl| sl.pushAllOff();
    }

    /// Mutes something, or not any more. Not saved.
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

    /// Solo, the same way: with any on, everything is muted that is not solo itself.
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

    /// All mutes and solos at once.
    pub fn setGlances(self: *Engine, g: Glances) void {
        self.glances = g;
        self.publishMasks();
    }

    /// Makes the masks out of the mutes and solos: one for the columns of samples, one for the SID
    /// voices, one for each synth. What is muted plays on silently, and is there at once when it
    /// comes back. This only writes words that `render` reads.
    fn publishMasks(self: *Engine) void {
        const g = &self.glances;
        const rig = &self.song.rig;
        const solo_any = g.soloAny();
        // Samples are in every column that the rig gives to no chip. A chip may sit on any columns,
        // so only the rig knows.
        const sd = rig.sdMask();
        var glance: u64 = 0;
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            if ((sd >> @intCast(chan)) & 1 == 1) continue;
            var sup = g.it_sum_mute or (g.chan_mute >> @intCast(chan)) & 1 == 1;
            if (solo_any and (g.solo_chans >> @intCast(chan)) & 1 == 0 and
                !g.it_sum_solo) sup = true;
            if (sup) glance |= @as(u64, 1) << @intCast(chan);
        }
        var gate: u16 = 0;
        for (0..sidrig.MAX_SIDS) |c| {
            for (0..sidrig.VOICES) |v| {
                // the project's own mutes are here, not in the .it (`song.sidPanMuted`)
                var sup = g.chip_mute[c] or
                    ((g.sid_mute | g.voice_mute) >> @intCast(c * 3 + v)) & 1 == 1;
                const ch: usize = rig.chips[c].chans[v];
                if (solo_any) {
                    const chan_solo = ch < itf.MAX_CHANNELS and
                        (g.solo_chans >> @intCast(ch)) & 1 == 1;
                    const strip_solo = g.chip_solo[c];
                    // a module's voices have no column, only this bit
                    const voice_solo =
                        (g.solo_voices >> @intCast(c * 3 + v)) & 1 == 1;
                    if (!chan_solo and !strip_solo and !voice_solo) sup = true;
                }
                if (sup) gate |= @as(u16, 1) << @intCast(c * 3 + v);
            }
        }
        // a DUST column is a chip of its own and muted as a whole
        var dmask: u8 = 0;
        for (0..sidrig.MAX_DUST) |s| {
            var sup = g.dust_mute[s];
            if (solo_any) {
                // solo by its strip or by its column
                const ch = sidrig.DUST_BASE + s;
                const chan_solo = (g.solo_chans >> @intCast(ch)) & 1 == 1;
                if (!chan_solo and !g.dust_solo[s]) sup = true;
            }
            if (sup) dmask |= @as(u8, 1) << @intCast(s);
        }
        // DUSK's eight, the same way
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

    /// Mutes everything but one strip. For a new Engine, before its first `render`; a `setGlances`
    /// after it would undo it. What is muted plays on silently, so all stems of a song fit
    /// together to the sample.
    pub fn setStemSolo(self: *Engine, so: Solo) void {
        const sd: u64 = if (self.player) |p| p.sid_mask else 0;
        const all: u64 = ~@as(u64, 0);
        // both synths off: `.syn` and `.dusk` below let one column of them back in
        if (self.dust) |d| d.mute.store(0b1111, .release);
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
                // voices that the project has muted stay muted in the stem
                self.sid.gate_mask.store(gate | self.glances.sid_mute, .release);
            },
        }
        if (self.sid_ok) self.sid.applyGateMask(); // before the first note, as in `build`
    }

    /// Plays one block of a pattern once, with everything else muted. For a new Engine with an IT
    /// module, before its first `render`.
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
        if (self.sid_ok) self.sid.applyGateMask(); // before the first note, as in `build`
    }

    // --------------------------------------------------------------- the sound

    /// The next `out.len / 2` frames, interleaved stereo. Any length: a longer buffer than the
    /// send effects have room for (8192 frames, options.zig) is rendered in pieces.
    ///
    /// How you cut a song into calls makes no difference to most songs, but to some it does, by a
    /// little. Three cases are known: a filtered sample that falls silent in the middle of a tick,
    /// a DUST voice whose level is on its way, and what comes after the end in the last buffer.
    /// With 4096 frames a call the samples are those of `duet --render`.
    pub fn render(self: *Engine, out: []f32) void {
        if (self.paused.load(.acquire)) {
            // only the clock goes on: the sound card has taken these frames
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
        // a stop, before anything is written into the send effects
        if (self.flush_request.swap(false, .acq_rel)) self.flushMixer();
        const frames = out.len / 2;
        // the frame this piece begins at, for the events
        const base = self.frames.load(.monotonic);
        if (self.player) |p| p.clock_base = base;
        self.sid.clock_base = base;
        var taps = fxm.Taps{};

        if (self.fx) |f| {
            if (f.begin(frames)) taps = f.taps(0, frames);
        }
        if (self.player) |p| p.render(out);
        // the chips, when no IT player renders them: a SID-Wizard module alone, or the keyboard
        if (!self.hybridOn() and self.coplay == null) self.sid.render(out, taps);
        if (self.fx) |f| f.process(out);
        self.master.process(out);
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

/// The same as a song.
fn testSong(gpa: std.mem.Allocator) !*song_mod.Song {
    const m = try testModule(gpa);
    errdefer m.deinit();
    const doc = try song_mod.Song.create(gpa);
    doc.module = m;
    return doc;
}

test "the Engine built in place is its own default literal, field by field" {
    // Other garbage under each of the two, so that a field nobody writes cannot match by luck.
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

test "graph: two Engines in one process do not share a tap" {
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
    // a's ring has the render, b's has nothing
    try t.expectEqual(@as(u64, 1024), a.tap.master.wpos.load(.acquire));
    try t.expectEqual(@as(u64, 0), b.tap.master.wpos.load(.acquire));
    // the same for the source somebody listens to
    _ = a.tap.probe.arm(.it_chan, 0);
    try t.expect(a.tap.probe.armed() != 0);
    try t.expectEqual(@as(u32, 0), b.tap.probe.armed());
}

test "graph: render is the same bytes whether the host asks in one span or many" {
    // samples only, 4096 frames a call and 64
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
    doc.rig.chips[0].model = .mos8580; // on CH53 to CH55
    const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
    defer eng.destroy();
    try t.expect(eng.hybridOn());
    // nothing muted, nothing solo
    try t.expectEqual(@as(u64, 0), eng.player.?.glance_mute.load(.monotonic));
    try t.expectEqual(@as(u16, 0), eng.sid.gate_mask.load(.acquire));
    // Solo for channel 1: the other columns of samples are muted, and all twelve SID voices, also
    // those of chips that are off. The SID's columns are not in the first mask.
    var g = Glances{ .solo_chans = 1 << 1 };
    eng.setGlances(g);
    const glance = eng.player.?.glance_mute.load(.monotonic);
    try t.expect(glance & (1 << 1) == 0);
    try t.expect(glance & (1 << 0) != 0);
    try t.expect(glance & doc.rig.sdMask() == 0);
    try t.expectEqual(@as(u16, 0xFFF), eng.sid.gate_mask.load(.acquire));
    // what the project has muted counts without any solo
    g = .{ .sid_mute = 0b010 };
    eng.setGlances(g);
    try t.expectEqual(@as(u16, 0b010), eng.sid.gate_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), eng.player.?.glance_mute.load(.monotonic));
    // solo for a chip: its three voices stay, the other nine and all samples go
    g = .{ .chip_solo = .{ true, false, false, false } };
    eng.setGlances(g);
    try t.expectEqual(@as(u16, 0xFF8), eng.sid.gate_mask.load(.acquire));
    try t.expect(eng.player.?.glance_mute.load(.monotonic) & 1 != 0);
    // a rebuild tells the new player the same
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
    // all 36 instruments are there from the start, so the chip is awake without a song that needs it
    doc.swi_pool.insts[0] = swinst.defaultInstrument();
    doc.swi_pool.insts[1] = swinst.defaultInstrument();
    keys.teardown();
    try keys.build(doc, .{});
    try t.expectEqual(swrig.SidRig.Mode.jam, keys.sw_rig.getMode());
    try t.expect(keys.sid.sids[0] != null); // survived the cycle
}

// ------------------------------------------- play, stop, seek, mute

/// Frames in one row of the test song (speed 6, tempo 125), and in its one pattern of 64 rows.
const ROW_FRAMES: u64 = 6 * 960;
const PASS_FRAMES: u64 = 64 * ROW_FRAMES;

fn renderUntilEnded(eng: *Engine, cap: u64) u64 {
    var buf: [1024 * 2]f32 = undefined;
    var done: u64 = 0;
    while (!eng.ended() and done < cap) : (done += 1024) eng.render(&buf);
    return eng.framesMixed();
}

test "host: playFrom(order, row) lands on the row; seek parks there and position says so" {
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
    // a row that the pattern does not have is row 0
    eng.playFrom(0, 200);
    eng.render(&buf);
    try t.expectEqual(@as(u16, 0), eng.position().row);
    // seek while it stands: it goes there and stays silent, and playOn begins there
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
    // one pattern over and over, from a row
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
    try t.expectEqual(pos0.frames + N / 2, pos1.frames); // only the clock went on
    b.unpause();
    b.render(after);
    try t.expectEqualSlices(f32, straight[N..], after); // from the middle, to the bit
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
    // Forever: no end in three passes. Then the switch: rows count from there on, so the song ends
    // when this one comes again.
    const live = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever });
    defer live.destroy();
    live.start();
    // 1440 frames go into a row (5760) without a rest. So the switch falls exactly between two rows,
    // and the next `render` takes it before row 2 begins.
    var buf: [1440 * 2]f32 = undefined;
    var done: u64 = 0;
    while (done < 3 * PASS_FRAMES) : (done += 1440) live.render(&buf);
    try t.expect(!live.ended());
    while (done < 3 * PASS_FRAMES + 2 * ROW_FRAMES) : (done += 1440) live.render(&buf);
    live.setLoop(.once);
    try t.expectEqual(4 * PASS_FRAMES + 2 * ROW_FRAMES, renderUntilEnded(live, 10 * PASS_FRAMES));
    // from the top there are two passes again
    twice.play();
    try t.expectEqual(2 * PASS_FRAMES, renderUntilEnded(twice, 10 * PASS_FRAMES));
}

test "host: a stop empties the mixer, and the next span is dead silence" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    // two channels into a delay with 95 % feedback, and nothing else that rings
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
    // the delay holds a second of echo
    const line = &eng.fx.?.delay.buf;
    var held: f32 = 0;
    for (line) |*side| for (side) |v| {
        held = @max(held, @abs(v));
    };
    try t.expect(held > 0.01);
    // stop: everything is silent at once
    eng.stop();
    eng.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
    held = 0;
    for (line) |*side| for (side) |v| {
        held = @max(held, @abs(v));
    };
    try t.expectEqual(@as(f32, 0), held);
    // the mixer's settings are still there
    eng.play();
    i = 0;
    while (i < 12) : (i += 1) eng.render(&buf);
    peak = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.01);
    // `rewind` does the same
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
    eng.setMute(.{ .dust = 2 }, true); // there is no DUST here: nothing happens
    eng.setSolo(.{ .chip = 0 }, true);
    try t.expectEqual(@as(u16, 0xFF8), eng.sid.gate_mask.load(.acquire));
    try t.expect(p.glance_mute.load(.monotonic) & 1 != 0);
    eng.setSolo(.{ .chip = 0 }, false);
    try t.expectEqual(@as(u16, 0), eng.sid.gate_mask.load(.acquire));
    try t.expectEqual(@as(u64, 0), p.glance_mute.load(.monotonic));
    // a target that does not exist is ignored
    eng.setMute(.{ .chip = 9 }, true);
    eng.setSolo(.{ .fx = 7 }, true);
    try t.expectEqual(@as(u4, 0), eng.glances.fx_solo);
}

/// What plays in the song below.
const ChunkFamily = enum { sw, sw_tight, dust, dust_notes, dusk, pcm };

/// A song with one kind of sound, rendered in one call of 16384 frames and in calls of `chunk`: the
/// difference against the signal, RMS (0 = the same). For the SID: an instrument on chip 1, with
/// samples beside it. DUST: D01. DUSK: K01 with the built-in wavetable.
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

/// That song, on top of `testSong`.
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
            // a start in the tick before its row, and one inside it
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
            // Eight notes, one every two ticks, from one patch to the other and back. D01 has full
            // sustain and the longest release. D02 takes its level from an envelope, has FM, and
            // starts its voices one after the other.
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
            // Every kind of ramp in the level of a sample: a note's beginning, a slide with `D04`, a
            // retrigger with `Q02`, a cut with `^^^`, and a note over another one.
            m.patterns[0].cells[1 * itf.MAX_CHANNELS + 0] = .{ .fx = 4, .fxparam = 0x04 }; // D04
            m.patterns[0].cells[1 * itf.MAX_CHANNELS + 1] = .{ .fx = 17, .fxparam = 0x02 }; // Q02
            m.patterns[0].cells[2 * itf.MAX_CHANNELS + 0] = .{ .note = itf.NOTE_CUT };
            m.patterns[0].cells[2 * itf.MAX_CHANNELS + 1] = .{ .note = 57, .ins = 1, .volcmd = .vol, .volparam = 32 };
        },
    }
    return doc;
}

/// One tick, two ticks, three sizes that never end on a tick, and that of `duet --render`.
const CHUNK_SIZES = [_]usize{ 960, 1920, 100, 480, 64, 4096 };

test "host: THE CHUNK LAW at a chip — exact at ANY buffer size" {
    // The register writes come between two calls, and there the chip has to stand on the very
    // sample. For that `Sid.render` gives reSID more cycles than it needs: when they run out, it
    // goes a little past the last one.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .sw, chunk));
}

test "THE CHUNK LAW at a chip with TIGHT on" {
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .sw_tight, chunk));
}

test "host: THE CHUNK LAW at a DUST slot — the same chip, the same law" {
    // the same `Sid.render`, but DUST cuts its spans at every millisecond, not at the ticks
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dust, chunk));
}

test "THE CHUNK LAW at a DUST slot whose notes are guarded and struck" {
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dust_notes, chunk));
}

test "host: THE CHUNK LAW at the IT side's own mixer — the declick's ramps and tails" {
    // A ramp belongs to the voice and is set up once, at the beginning of a tick. So one that a
    // buffer's end cuts in two goes on where it was.
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .pcm, chunk));
}

test "host: THE CHUNK LAW at a DUSK slot — software, and pinned so the claim covers every family" {
    // there is no chip in DUSK, but the documentation says that it holds for everything
    const gpa = t.allocator;
    for (CHUNK_SIZES) |chunk| try t.expectEqual(@as(f64, 0), try chunkRatio(gpa, .dusk, chunk));
}

// ------------------------------------------- an Engine without send effects

/// Notes the size of everything it is asked for, in order, and can refuse one size, as if there
/// were no memory for it.
const CountingAlloc = struct {
    parent: std.mem.Allocator,
    sizes: [64]usize = undefined,
    n: usize = 0,
    bytes: usize = 0,
    /// Refuses everything of exactly this size.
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

/// The files of one folder, for projects. It keeps what it has handed out until `deinit`, up to
/// eight files; a project asks for two at most.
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

/// Opens a project of that folder.
fn openCorpusZon(gpa: std.mem.Allocator, dir: []const u8, file: []const u8) !*song_mod.Song {
    var pbuf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, file });
    const zon = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(zon);
    var r = CorpusResolver{ .gpa = gpa, .dir = dir };
    defer r.deinit();
    return song_mod.Song.open(gpa, zon, .zon, .{ .ctx = &r, .fetch = CorpusResolver.fetch }, null);
}

/// The first `frames` of an Engine, `chunk` a call.
fn renderFrames(gpa: std.mem.Allocator, eng: *Engine, frames: usize, chunk: usize) ![]f32 {
    const out = try gpa.alloc(f32, frames * 2);
    errdefer gpa.free(out);
    eng.start();
    var off: usize = 0;
    while (off < out.len) : (off += chunk * 2) eng.render(out[off..@min(off + chunk * 2, out.len)]);
    return out;
}

/// The difference against the signal, RMS (0 = the same).
fn rmsRatio(a: []const f32, b: []const f32) f64 {
    var e2: f64 = 0;
    var s2: f64 = 0;
    for (a, b) |x, y| {
        e2 += @as(f64, x - y) * @as(f64, x - y);
        s2 += @as(f64, x) * @as(f64, x);
    }
    return if (s2 == 0) 0 else @sqrt(e2 / s2);
}

/// `want` without the first `size` in it.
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

test "send_fx off makes exactly today's requests minus the rack, on every family; a rebuild reads the switch both ways" {
    const gpa = t.allocator;
    const RACK = @sizeOf(fxm.FxRack);
    // for an .it: the Engine, the map that finds the end, the player, and the send effects only when
    // they are on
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
        try t.expect(off.player.?.fx == null);
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player), RACK }, on_a.recorded());
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player) }, off_a.recorded());
        try t.expectEqual(on_a.bytes - RACK, off_a.bytes);
        // a rebuild makes a new player and nothing else
        try off.rebuild();
        try t.expect(off.fx == null);
        try t.expectEqualSlices(usize, &.{ @sizeOf(Engine), @sizeOf(pl.VisitedMap), @sizeOf(pl.Player), @sizeOf(pl.Player) }, off_a.recorded());
    }
    // The switch on an Engine that has played already. Off: the effects are freed, and it sounds as
    // one that never had them. On: they are there again.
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
    // with a chip, DUST, DUSK and samples: the same without the one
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

test "a room with no send renders the same bytes with the rack and without — every family, any buffer size" {
    // Effects that nobody sends to change nothing, not a bit of it. So it makes no difference to
    // leave them out, however long the calls are.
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

test "a song WITH sends plays its dry mix with the switch off — the old out-of-memory road, to the sample" {
    // Three projects that send: samples into a reverb (sends.zon), a chip into a reverb
    // (sending-demo.zon), and DUSK into a delay (dusk-strips.zon). None of tests/corpus/ sends from
    // DUST, which does it as DUSK does.
    //
    // Without the effects they have to sound as in two other Engines: one that found no memory for
    // them, and one that has them all switched off. And not as the one that sends, or this would
    // prove nothing.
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

        // no memory for the effects
        var oom_a = CountingAlloc{ .parent = gpa, .refuse_len = @sizeOf(fxm.FxRack) };
        const oom = try Engine.create(oom_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000 });
        defer oom.destroy();
        try t.expectEqual(@as(usize, 1), oom_a.refused);
        try t.expect(oom.fx == null);
        const oom_out = try renderFrames(gpa, oom, FRAMES, 4096);
        defer gpa.free(oom_out);

        // the effects are there, and all are off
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
        try t.expectEqualSlices(f32, oom_out, unarmed_out); // these two are the same

        // the switch, with two lengths of calls
        for ([_]usize{ 4096, 128 }) |chunk| {
            var off_a = CountingAlloc{ .parent = gpa, .refuse_len = @sizeOf(fxm.FxRack) };
            const off = try Engine.create(off_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000, .send_fx = false });
            defer off.destroy();
            try t.expectEqual(@as(usize, 0), off_a.refused); // it never asked
            const dry = try renderFrames(gpa, off, FRAMES, chunk);
            defer gpa.free(dry);
            try t.expectEqualSlices(f32, oom_out, dry);
        }
        // and it does send
        try t.expect(rmsRatio(wet, oom_out) > 0.01);
    }
}

test "the verbs on an Engine with no rack — mute, solo, stop, rewind, duration" {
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

    // Mute and solo for effects that are not there: remembered, and nothing is heard of it. The song
    // plays on, as with effects that are all off.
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

    // stop and rewind are silent at once, play sounds again, pause holds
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

    // The length is the same without the effects, and measuring it never asks for them.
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

// ------------------------------------------- the sizes of the buffers

test "every span buffer and every ring is the size its compile-time knob says, and a long block is sliced at the FX bus" {
    // the sizes of src/options.zig have to get to every buffer they are for
    const o = @import("options.zig");
    const span = o.span_frames;
    const len = struct {
        fn of(comptime T: type, comptime field: []const u8) usize {
            return @typeInfo(@FieldType(T, field)).array.len;
        }
    }.of;
    try t.expectEqual(span, dsp.SPAN_FRAMES);
    // the send effects' buses, and with them the pieces that `render` cuts: two spans
    try t.expectEqual(2 * span, fxm.FX_SPAN);
    // the IT player's scratch
    try t.expectEqual(span * 2, len(pl.Player, "sum_buf"));
    try t.expectEqual(span * 2, len(pl.Player, "eq_scratch"));
    // the chips, DUST, DUSK
    try t.expectEqual(span, len(sid_eng.SidEngine, "tmp"));
    try t.expectEqual(span, len(sid_eng.SidEngine, "ftmp"));
    try t.expectEqual(span * 2, len(sid_eng.SidEngine, "stmp"));
    try t.expectEqual(span, len(dustrack.DustRack, "tmp"));
    try t.expectEqual(span, len(dustrack.DustRack, "ftmp"));
    try t.expectEqual(span * 2, len(dustrack.DustRack, "stmp"));
    try t.expectEqual(span * 2, len(duskrack.DuskRack, "stmp"));
    try t.expectEqual(span, len(duskrack.DuskRack, "scratch"));
    try t.expectEqual(span, len(duskrack.DuskRack, "scratch_r"));
    // the send effects
    try t.expectEqual(fxm.FX_SPAN * 2, @typeInfo(@typeInfo(@FieldType(fxm.FxRack, "bus")).array.child).array.len);
    try t.expectEqual(fxm.FX_SPAN, len(fxm.FxRack, "duck_scratch"));
    // the two rings and the table
    try t.expectEqual(o.tap_ring_frames * 2, len(tapm.Tap, "buf"));
    try t.expectEqual(o.event_ring_cap, len(events.Ring, "buf"));
    try t.expectEqual(o.song_end_table_len, len(pl.VisitedMap, "table"));

    // A call with more than one bus has room for: it is cut into pieces, the last one here has 17
    // frames, and the samples are those of calls with 17 frames each.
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

/// The length as `duration` finds it, but with the send effects.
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

test "duration()'s dry run never builds the rack, and measures what a dry run with the rack measures" {
    // The send effects change the sound, never the length. So `duration` leaves them out, also for
    // an Engine that has them, and finds the same frame as with them. Songs: one that ends after a
    // pass, three projects that send, and a SID-Wizard module alone.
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
        const swm = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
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
        try t.expect(on.fx != null); // this Engine has them
        var off_a = CountingAlloc{ .parent = gpa };
        const off = try Engine.create(off_a.allocator(), doc, .{ .sid_mute = doc.sid_mute }, .{ .sample_rate = 48000, .send_fx = false });
        defer off.destroy();

        const on_before = on_a.n;
        const len = try on.duration(cs.cap);
        // measuring asked for the same as an Engine without them does
        try t.expect(on_a.n <= on_a.sizes.len);
        try t.expectEqualSlices(usize, off_a.recorded(), on_a.recorded()[on_before..]);
        for (on_a.recorded()[on_before..]) |n| try t.expect(n != @sizeOf(fxm.FxRack));
        // and the length is the same three times
        try t.expectEqual(try dryRunWithRack(gpa, doc, doc.sid_mute, 48000, cs.cap), len);
        try t.expectEqual(try off.duration(cs.cap), len);
        if (cs.ends) try t.expect(len < cs.cap); // it ended by itself
        if (doc.room.fx.delay.on or doc.room.fx.reverb.on or doc.room.fx.chorus.on or doc.room.fx.drive.on)
            rack_live_somewhere = true;
    }
    try t.expect(rack_live_somewhere); // at least one song used them, or this would prove nothing
}

// ------------------------------------------------- the event ring

/// Everything that is in the ring.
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
            // `.times(1)`: the list begins again after the first pass, and once more a tick before
            // the song ends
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
    // it has ended, and tells nothing more
    var buf: [256 * 2]f32 = undefined;
    eng.render(&buf);
    try t.expect(eng.events.pop() == null);
}

test "the first events after a play, a jump and a loop are stamped where they sound" {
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

test "ring: the stream is the same whatever the host's buffer size" {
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

test "ring: a DUSK note_on's frame is the trace road's own stamp (the two clocks agree)" {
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
    // it also says which tick that is
    for (evs) |ev| if (ev.kind == .note_on and ev.dialect == .dusk and ev.row == 9)
        try t.expectEqual(@as(u8, 2), ev.tick);
}

test "host: duration() is the frame the transport ends on, whatever Engine asks" {
    const gpa = t.allocator;
    const doc = try testSong(gpa);
    defer doc.destroy();
    const live = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000, .loop = .forever, .jam = true });
    defer live.destroy();
    try t.expectEqual(PASS_FRAMES, try live.duration(100 * PASS_FRAMES));
    // a song that is longer than the cap has its length
    try t.expectEqual(@as(u64, 10 * ROW_FRAMES), try live.duration(10 * ROW_FRAMES));
    // measuring has not moved the Engine that was asked
    try t.expectEqual(@as(u64, 0), live.frames.load(.monotonic));
    try t.expect(live.events.pop() == null);
}

test "stop: a SID-Wizard module's chips go silent on a player with NO jam lane (the web player's road)" {
    const gpa = t.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const doc = try song_mod.Song.open(gpa, bytes, .swm, null, null);
    defer doc.destroy();
    // no keyboard, so the chip is not called 50 times a second for it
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
    // silent from the next `render` on, but for the chip's filter, which rings for a moment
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
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20);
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
    // The same number of frames in both, or one would have some rows more. The module is called
    // every 480 frames, and 128 do not go into that without a rest.
    const total: u64 = 4096 * 47;
    var done: u64 = 0;
    while (done < total) : (done += 4096) big.render(a);
    done = 0;
    while (done < total) : (done += 128) small.render(a[0 .. 128 * 2]);

    const ea = try drainEvents(gpa, big);
    defer gpa.free(ea);
    const eb = try drainEvents(gpa, small);
    defer gpa.free(eb);
    // the module is called 50 times a second, or `fspeed` times as often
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

// ------------------------------------------- an instrument as one WAV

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

test "a wav sheet's slice is the note played alone, equal slices, the tail rings and fades" {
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
    // each part is the same as that note alone
    for (0..3) |k| {
        var one = SheetCollect{ .gpa = gpa };
        defer one.data.deinit(gpa);
        _ = try sheetRun(gpa, doc, target, @intCast(37 + k), 1, &one);
        try t.expectEqualSlices(f32, one.data.items, all.data.items[k * slice * 2 .. (k + 1) * slice * 2]);
    }
    // the tail rings on after the note, and fades to nothing
    const s0 = all.data.items[0 .. slice * 2];
    var after: f32 = 0;
    for (s0[4410 * 2 .. 6000 * 2]) |x| after = @max(after, @abs(x));
    try t.expect(after > 1e-4);
    try t.expect(@abs(s0[s0.len - 1]) < 1e-6 and @abs(s0[s0.len - 2]) < 1e-6);
    // and they are not one note three times
    try t.expect(!std.mem.eql(f32, all.data.items[0..slice * 2], all.data.items[slice * 2 .. slice * 4]));
}

test "every family sounds through the sheet's keyboard road" {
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

/// Renders until the tune's player has been called `call` times.
fn renderToCall(eng: *Engine, call: u32) void {
    var buf: [32 * 2]f32 = undefined;
    while (eng.sw_player.?.call_no < call and !eng.ended()) eng.render(&buf);
}

/// Do two co-plays stand at the same place, the tune in all it knows and the .it in where it is?
fn sameCoPlay(a: *const Engine, b: *const Engine) !void {
    const x = a.sw_player.?;
    const y = b.sw_player.?;
    try t.expectEqual(x.call_no, y.call_no);
    for (x.tracks[0..x.n_tracks], y.tracks[0..y.n_tracks]) |p, q| try t.expectEqual(p, q);
    try t.expectEqualSlices(u8, &x.tempo_tbl, &y.tempo_tbl);
    for (x.chips[0..x.n_chips], y.chips[0..y.n_chips]) |p, q| {
        for (p.voices, q.voices) |v, w| try t.expectEqual(v, w);
        inline for (.{ "main_vol", "flt_band", "fswitch", "reso_nib" }) |f| try t.expectEqual(@field(p, f), @field(q, f));
    }
    try t.expectEqual(x.seq_volu, y.seq_volu);
    try t.expectEqual(x.mul_cnt, y.mul_cnt);
    const p = a.player.?;
    const q = b.player.?;
    try t.expectEqual(.{ p.cur_order, p.row, p.speed, p.tempo, p.global_vol }, .{ q.cur_order, q.row, q.speed, q.tempo, q.global_vol });
    for (&p.channels, &q.channels) |*v, *w|
        try t.expectEqual(.{ v.patloop_row, v.patloop_count, v.chan_vol, v.pan }, .{ w.patloop_row, w.patloop_count, w.chan_vol, w.pan });
}

test "co-play: from a line of either list both halves stand where they stand after play and waiting" {
    const gpa = t.allocator;
    // the second one has phrases of its own length on each track
    for ([_][]const u8{ "congabeat.swm", "phrase-lens.swm" }) |file| for ([_]bool{ false, true }) |tight| {
        const it = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/coplay/co-demo.it", 1 << 24);
        defer gpa.free(it);
        const song = try song_mod.Song.openIt(gpa, it);
        defer song.destroy();
        var pbuf: [64]u8 = undefined;
        const tune = try std.fs.cwd().readFileAlloc(gpa, try std.fmt.bufPrint(&pbuf, "tests/corpus/swm/{s}", .{file}), 1 << 20);
        defer gpa.free(tune);
        song.sw_module = try swmod.load(gpa, tune);
        song.rig.chips[0].model = .mos8580;
        // ... and more of them than its lists have, in another order on each track. Two set a
        // transpose, and a list that is through starts over
        if (std.mem.eql(u8, file, "phrase-lens.swm")) for ([_][]const u8{
            &.{ 1, 2, 3, 1, 2, 0xFF, 0 }, &.{ 2, 0x92, 3, 1, 1, 0xFF, 2 }, &.{ 3, 3, 1, 0x8E, 0xA6, 0xFF, 0 },
        }, 0..) |list, i| {
            const seqs = song.sw_module.?.sequences;
            const new = try swmod.allocSeq(gpa, list);
            swmod.freeSeq(gpa, seqs[i]);
            seqs[i] = new;
        };
        // What the .it's first pattern leaves: a speed, a tempo, a global volume, a channel's
        // volume and pan. It has a loop, and goes on to row 8 of the next order.
        const first = &song.module.?.patterns[song.module.?.orders[0]];
        for ([_][4]u8{
            .{ 2, 5, 1, 4 },     .{ 3, 5, 20, 0x8C }, .{ 4, 5, 22, 0x60 },  .{ 5, 5, 13, 0x10 },
            .{ 6, 5, 24, 0 },    .{ 8, 6, 19, 0xB0 }, .{ 11, 6, 19, 0xB2 }, .{ @intCast(first.rows - 1), 6, 3, 8 },
        }) |c| first.cells[@as(usize, c[0]) * itf.MAX_CHANNELS + c[1]] = .{ .fx = c[2], .fxparam = c[3] };
        song.rig.timing = if (tight) .tight else .exact;
        const waited = try Engine.create(gpa, song, .{}, .{ .sample_rate = 8000, .loop = .forever });
        defer waited.destroy();
        const jumped = try Engine.create(gpa, song, .{}, .{ .sample_rate = 8000, .loop = .forever });
        defer jumped.destroy();
        // no chip needs to be rendered for this
        waited.hush(true);
        jumped.hush(true);
        waited.play();
        var lines: usize = 0;
        for (0..song.module.?.orders.len) |o| {
            const at = (try jumped.playBoth(.{ .it = .{ .order = @intCast(o) } })).?;
            if (at.alone) continue;
            lines += 1;
            var buf: [32 * 2]f32 = undefined;
            jumped.render(&buf); // it takes the place over
            if (jumped.sw_player.?.call_no < waited.sw_player.?.call_no) continue; // a list that goes back
            renderToCall(waited, jumped.sw_player.?.call_no);
            for (0..300) |_| {
                try sameCoPlay(waited, jumped);
                const next = waited.sw_player.?.call_no + 1;
                renderToCall(waited, next);
                renderToCall(jumped, next);
            }
        }
        try t.expect(lines > 10);
        // ... and from the tune's list, on each track
        var started: usize = 0;
        for (0..song.sw_module.?.tracks()) |track| {
            const again = try Engine.create(gpa, song, .{}, .{ .sample_rate = 8000, .loop = .forever });
            defer again.destroy();
            again.hush(true);
            again.play();
            const list = song.sw_module.?.sequences[track];
            const last = std.mem.indexOfAny(u8, list, &.{ 0xFE, 0xFF }).?;
            for (0..@min(last + 1, 8)) |line| {
                const at = (try jumped.playBoth(.{ .tune = .{ .track = @intCast(track), .pos = @intCast(line) } })) orelse continue;
                started += 1;
                var pos: usize = line; // over settings and the jump, to the phrase
                while (list[pos] >= 0x80) {
                    if (list[pos] == 0xFF) {
                        pos = list[pos + 1];
                    } else if (list[pos + 1] == 0xFF) { // cancels the jump: the last phrase again
                        while (list[pos] >= 0x80) pos -= 1;
                    } else pos += 1;
                }
                var buf: [32 * 2]f32 = undefined;
                jumped.render(&buf);
                renderToCall(again, jumped.sw_player.?.call_no);
                try sameCoPlay(again, jumped);
                // the .it begins with a whole row, so the line may be a few ticks away
                if (at.pos != pos) {
                    renderToCall(jumped, jumped.sw_player.?.call_no + 32 * song.sw_module.?.header.fspeed);
                    try t.expectEqual(@as(u8, @intCast(pos)), jumped.sw_player.?.tracks[track].ui_seq);
                }
            }
        }
        try t.expect(started >= 2 * song.sw_module.?.tracks());
    };
}

test "co-play: a line the .it never gets to plays that half alone, and no note of the tune hangs" {
    const gpa = t.allocator;
    const it = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/coplay/co-demo.it", 1 << 24);
    defer gpa.free(it);
    const tune = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(tune);
    for ([_]bool{ false, true }) |tight| {
        const song = try song_mod.Song.openIt(gpa, it);
        defer song.destroy();
        song.sw_module = try swmod.load(gpa, tune);
        song.rig.chips[0].model = .mos8580;
        song.rig.timing = if (tight) .tight else .exact;
        song.module.?.orders[2] = 0xFF; // what is behind it is never played
        const eng = try Engine.create(gpa, song, .{}, .{ .sample_rate = 8000, .loop = .forever });
        defer eng.destroy();
        const at = (try eng.playBoth(.{ .it = .{ .order = 4 } })).?;
        try t.expect(at.alone and at.order == 4);
        for (eng.coplay.?.middle.?.chips.regs[0][0..21], 0..) |r, i| if (i % 7 == 4) try t.expectEqual(@as(u8, 0), r & 1);
        // from the end mark the song starts over, with its tune, and so it does behind the list
        for ([_]u16{ 2, 9999 }) |o| {
            const top = (try eng.playBoth(.{ .it = .{ .order = o } })).?;
            try t.expect(!top.alone and top.order == 0 and top.row == 0);
        }
    }
}

test "a start from the top begins with the column's own patch, a continue goes on with the last one" {
    const gpa = t.allocator;
    var buf: [2048 * 2]f32 = undefined;
    for ([_]ChunkFamily{ .dust, .dusk }) |fam| {
        const doc = try familySong(gpa, fam);
        defer doc.destroy();
        const base: usize = if (fam == .dust) sidrig.DUST_BASE else sidrig.DUSK_BASE;
        // two notes that name no patch: they take the column's
        for ([_]usize{ 0, 8 }) |row| doc.module.?.patterns[0].cells[row * itf.MAX_CHANNELS + base].ins = 0;
        doc.rig.dust[0].patch = 2;
        doc.rig.dusk[0].patch = 2;
        const eng = try Engine.create(gpa, doc, .{}, .{ .sample_rate = 48000 });
        defer eng.destroy();
        const now = struct {
            fn f(e: *const Engine, of: ChunkFamily) u8 {
                return if (of == .dust) e.dust.?.slots[0].patch_idx else e.dusk.?.slots[0].patch_idx;
            }
        }.f;
        const key: Jam = if (fam == .dust) .{ .dust = .{ .slot = 0, .note = 49, .patch = 6 } } else .{ .dusk = .{ .slot = 0, .note = 49, .patch = 6 } };
        eng.start();
        eng.render(&buf);
        try t.expectEqual(@as(u8, 2), now(eng, fam));
        // the keyboard plays another one, and it stays in hand: also after a stop
        try t.expect(eng.noteOn(key));
        eng.render(&buf);
        try t.expectEqual(@as(u8, 5), now(eng, fam));
        eng.stop();
        eng.render(&buf);
        eng.start();
        eng.render(&buf);
        try t.expectEqual(@as(u8, 5), now(eng, fam));
        // from the top: as an export begins
        eng.rewind();
        eng.start();
        eng.render(&buf);
        try t.expectEqual(@as(u8, 2), now(eng, fam));
        // the column gets another one of its own, under the running song
        var was: Engine.Before = undefined;
        was.take(doc);
        doc.rig.dust[0].patch = 9;
        doc.rig.dusk[0].patch = 9;
        eng.edited(&was, null);
        try t.expectEqual(@as(u8, 9), now(eng, fam));
        try t.expect(eng.noteOn(key));
        eng.render(&buf);
        eng.rewind();
        eng.start();
        eng.render(&buf);
        try t.expectEqual(@as(u8, 9), now(eng, fam));
    }
}
