//! THE SONG IS ONE (XXI.b, block XXI LIBDUET) — `Song`, the DOCUMENT.
//!
//! Everything loadable and savable, and nothing that renders: the IT
//! module, the SW module, the S## pool (an ADDRESS SPACE that belongs
//! to the session even when empty — the slot law), the two patch
//! banks, the rig, the room and its saved mutes, the chord table, the
//! bounce knobs, the labels the container carries. It is what the
//! tracker's `Session` used to hold in ITS fields beside the UI half,
//! and what `render.Spec` used to copy by value beside its job facts —
//! the same shape twice (DESIGN-LIBDUET § 4.1), given one owner here.
//!
//! The Engine (graph.zig) binds to a `*const Song` and reads it by
//! pointer forever after: the module (patterns, orders, the sample
//! bank), the pool (the jam's voices hold pointers into it — GOTCHAS),
//! the room and its generation, the chord slice (re-read every frame:
//! the buffer never moves, a torn length is one of two valid lengths),
//! the two banks (THE STALE JAM: never a copy). So a Song is HEAP-
//! ALLOCATED and does not move while an Engine is bound; a bounce
//! takes a `shadow` — the by-value parts copied, the module pointers
//! shared — and binds its own Engine to that.
//!
//! Opening is bytes-in: `open` takes a file's bytes and, for the `.zon`
//! container, a RESOLVER the host provides for the song files the
//! container names — the library never opens a file (§ 3). Saving is
//! the writers' business (`project.serialize`, `it/writer`, ...);
//! `saveSpec` hands them this document's half.

const std = @import("std");
const itf = @import("it/format.zig");
const itl = @import("it/loader.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const swexport = @import("sid/swexport.zig");
const sid_eng = @import("sid/engine.zig");
const sidrig = @import("sid/rig.zig");
const dustm = @import("sid/dust.zig"); // DUST (XIII) — the pure core
const duskm = @import("sid/dusk.zig"); // DUSK (XIV) — the wavetable core
const dsp = @import("audio/dsp.zig");
const project = @import("project.zig");
const events = @import("events.zig"); // THE MARKERS' type (XXI.d)
const inplace = @import("inplace.zig"); // XXIX.B2: the document is built through a pointer

// ------------------------------------------------------------ the pool

/// THE S## POOL — and since M27/VIII.3b it is an ADDRESS SPACE, not a
/// list: all `CAP` slots exist from the first frame, the ones nobody
/// filled holding `swinst.blankInstrument()`. Shared read-only between
/// the UI, the audio-thread jam and the hybrid.
pub const SwiPool = struct {
    /// THE S## ADDRESS SPACE (m64's ruling, VIII.3b). 36 =
    /// `instCap(1)` = `MAX_SW_INSTRUMENTS`, and it does NOT move with
    /// the rig. An S## number is a name the user typed into an SD
    /// column, so the array must not shrink under a running session
    /// when a chip is switched on — and the array is what the audio
    /// thread holds a slice of. The EXPORT cap (36/29/26/22 by chip
    /// count) stays exactly what it always was: a refusal at the door,
    /// drawn per-slot in the rack and said again at export.
    ///
    /// It also fits comfortably inside what an SD column can NAME: the
    /// SW dialect rails the ins byte at `$3E` (`$3F` legato, `$40+`
    /// small-FX), so `$01-$24` is a pool the grid can always reach.
    pub const CAP: usize = swexport.MAX_SW_INSTRUMENTS;

    insts: []swinst.SwInstrument = &.{},
    /// XVII — the ORIGIN LABELS, parallel to `insts`: the basename an
    /// instrument arrived under, heap-duped. Never a path, never
    /// resolved, never written to. The `paths[]` and `dirty[]` arrays
    /// that used to sit here are GONE with block XVII: an instrument
    /// lives in the project now, so there is no file behind a slot to be
    /// out of date with, and nothing here to write through to.
    names: [][]const u8 = &.{},

    /// Build the pool's address space: `CAP` slots, blank, with `src`
    /// copied into the head (the loader hands them over packed, in the
    /// order the CLI named them). Every construction path goes through
    /// here, so "all 36 slots exist" is true by construction rather than
    /// by everyone remembering — `Module.initSamples`' rule, one file
    /// over. `names` MOVE (the caller duped them).
    pub fn init(
        allocator: std.mem.Allocator,
        insts: []const swinst.SwInstrument,
        names: []const []const u8,
    ) !SwiPool {
        const cap = @max(CAP, insts.len);
        const list = try allocator.alloc(swinst.SwInstrument, cap);
        errdefer allocator.free(list);
        const nm = try allocator.alloc([]const u8, cap);
        @memcpy(list[0..insts.len], insts);
        @memset(list[insts.len..], swinst.blankInstrument());
        @memcpy(nm[0..names.len], names);
        @memset(nm[names.len..], "");
        return .{ .insts = list, .names = nm };
    }

    /// XVII.A1 — THE POOL, FROM THE CONTAINER. A `.zon` open reads no
    /// file outside itself: the bodies came in with the project and
    /// `project.parse` already parsed them, so this is a copy. An empty
    /// bank is a session with no SW instruments, which still gets the
    /// full address space (THE ADDRESS SPACE BELONGS TO THE SESSION).
    pub fn fromBank(allocator: std.mem.Allocator, bank: []const project.SwiSlot) !SwiPool {
        var pool = try init(allocator, &.{}, &.{});
        errdefer pool.deinit(allocator);
        for (bank, 0..) |slot, i| {
            if (i >= pool.insts.len) break;
            pool.insts[i] = slot.inst;
            allocator.free(pool.names[i]);
            pool.names[i] = try allocator.dupe(u8, slot.from);
        }
        return pool;
    }

    /// THE SLOT LAW's derivation, the pool's half: how many slots hold
    /// something = the highest non-blank + 1. `insts.len` is the
    /// ADDRESS SPACE and answers "what can a cell name"; this answers
    /// "what does this session have" — the export cap, the file mode,
    /// the receipts and every count on screen read THIS one.
    pub fn count(self: *const SwiPool) usize {
        var n = self.insts.len;
        while (n > 0 and self.insts[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// Where an add LANDS (the `firstBlankSample` rule, s51): clearing
    /// S01 and adding puts the newcomer back in S01 and leaves S02
    /// alone. Null = every slot holds something.
    pub fn firstBlank(self: *const SwiPool) ?usize {
        for (self.insts, 0..) |*i, k| {
            if (i.isBlank()) return k;
        }
        return null;
    }

    /// Put an instrument in the FIRST BLANK SLOT, taking ownership of
    /// `name` (heap-duped by the caller). Returns the slot.
    ///
    /// Since M27 nothing grows: the address space was allocated once, so
    /// this is a store, not a realloc — which is also why the whole
    /// "run it inside the device-stopped window" dance no longer has an
    /// array to protect. The caller still does, for the graph.
    /// `error.PoolFull` is the address space's own ceiling ($24).
    pub fn add(
        self: *SwiPool,
        allocator: std.mem.Allocator,
        inst: swinst.SwInstrument,
        name: []u8,
    ) !usize {
        const idx = self.firstBlank() orelse return error.PoolFull;
        self.insts[idx] = inst;
        allocator.free(self.names[idx]);
        self.names[idx] = name;
        return idx;
    }

    /// Store an instrument in a NAMED slot (the per-slot LOAD, the undo
    /// road's restore); the label is duped here.
    pub fn set(
        self: *SwiPool,
        allocator: std.mem.Allocator,
        idx: usize,
        inst: swinst.SwInstrument,
        name: []const u8,
    ) !void {
        if (idx >= self.insts.len) return error.BadSlot;
        const name_d = try allocator.dupe(u8, name);
        self.insts[idx] = inst;
        allocator.free(self.names[idx]);
        self.names[idx] = name_d;
    }

    /// Blank a slot IN PLACE — under THE SLOT LAW a hole is a legal
    /// state of the pool (the `poolRemove`/`poolInsert` pair that used
    /// to close and re-open holes is gone with VIII.3b).
    pub fn clear(self: *SwiPool, allocator: std.mem.Allocator, idx: usize) void {
        if (idx >= self.insts.len) return;
        self.insts[idx] = swinst.blankInstrument();
        allocator.free(self.names[idx]);
        self.names[idx] = "";
    }

    pub fn deinit(self: *SwiPool, allocator: std.mem.Allocator) void {
        for (self.names) |n| allocator.free(n);
        if (self.names.len > 0) allocator.free(self.names);
        if (self.insts.len > 0) allocator.free(self.insts);
    }
};

// -------------------------------------------------------- the rig laws
// Engine logic that used to wear a keypress in main.zig (DESIGN-LIBDUET
// § 6.4): how a document's rig is derived from its files and flags.

/// The fresh duet's rig: the default PCM width, chip 0 at its home.
pub fn templateRig(model: sid_eng.Model) sidrig.Rig {
    var r = sidrig.Rig.init(); // chans are already the fixed home
    r.it_channels = sidrig.DEFAULT_IT_CHANNELS;
    r.chips[0].model = @enumFromInt(@intFromEnum(model));
    return r;
}

/// The legacy single-chip rig: `--sid-channels 4,5,6` and every
/// pre-session-17 project file. Chip 0 is bound free-form wherever the
/// flag pointed it; chips 1-3 stay parked. `it_channels` is what the
/// module actually uses, clamped under the SD home while there is a chip.
pub fn legacyRig(chans: [3]u8, count: usize, model: sid_eng.Model, it_chans: usize) sidrig.Rig {
    var r = sidrig.Rig.init();
    // with no chip there is no SD home to stay under (XXXV.7: 52 here hid
    // CH53-CH64 of a 64-channel `.it`)
    var limit = @min(it_chans, if (count > 0) sidrig.IT_CAP else sidrig.MAX_CHANNELS);
    if (count > 0) {
        // The PCM columns are the ones BELOW the SD block. A free-form
        // rig puts its voices mid-grid (the template's own SD05-07 sit at
        // 0-based 4,5,6 under four PCM columns), so the IT count is the
        // first bound SID channel — not the module's used-channel count,
        // which counts the SID columns too. An IT channel that somehow
        // lives ABOVE the block parks: honest, and no rig has one.
        var cs: [3]u8 = @splat(sidrig.UNBOUND);
        for (0..@min(count, 3)) |v| {
            cs[v] = chans[v];
            limit = @min(limit, @as(usize, chans[v]));
        }
        r.chips[0].chans = cs;
        r.chips[0].model = @enumFromInt(@intFromEnum(model));
    }
    r.it_channels = @intCast(@max(@as(usize, 1), limit));
    return r;
}

/// `--sid-model`, TYPED: every live chip takes the model; a parked chip
/// stays parked and a DUST slot keeps its own (`rig.DustSlot.model`).
pub fn forceChipModels(r: *sidrig.Rig, model: sid_eng.Model) void {
    for (&r.chips) |*c| {
        if (c.model != null) c.model = @enumFromInt(@intFromEnum(model));
    }
}

/// A MODULE'S PCM WIDTH, and the one place the two answers live
/// (IX.1, m64's ruling): a song **with** content opens at the columns
/// it uses, a song **without** any opens at the fresh default. The cap is
/// what the live rig leaves free (`Rig.itCap`).
pub fn itColsOf(m: *const itf.Module, r: *const sidrig.Rig) u8 {
    const cap = r.itCap();
    // a co-play's grid ends before the song does: full, and it all plays
    // (`Rig.notSamples`)
    if (r.rigChanCount() == 0 and (m.contentChannels() orelse 0) > cap) return @intCast(cap);
    // measured BELOW the cap: the cells above it are the SID, DUST and
    // DUSK columns' own, kept in the `.it` at the channels they stand on
    const want: usize = if (m.contentChannelsBelow(cap)) |n|
        @max(n, itf.MIN_CHANNELS)
    else
        sidrig.DEFAULT_IT_CHANNELS;
    return @intCast(@max(@as(usize, 1), @min(want, cap)));
}

/// THE MEASURED PCM WIDTH of a module under a rig (IX.1): the columns
/// the song uses below the rig's cap, and below the lowest bound voice —
/// legacyRig's own rule, because a free-form rig sits mid-grid. One
/// function, because the live open and the `--dump-screen` twin must
/// answer alike for a project that does not declare `.it_channels`
/// (the twin used to keep the project reader's inference instead).
pub fn measuredItChannels(r: *const sidrig.Rig, m: *const itf.Module) u8 {
    var limit: usize = itColsOf(m, r);
    for (r.chips) |c| {
        if (c.model == null) continue;
        for (c.chans) |ch| {
            if (ch < sidrig.MAX_CHANNELS) limit = @min(limit, @as(usize, ch));
        }
    }
    return @intCast(@max(@as(usize, 1), limit));
}

/// The channel pans as a project's `.it` carries them: the columns that hold
/// no samples pan-DISABLED (bit 7), so that another tracker is silent there and
/// does not play what our dialects happen to mean to it (the SID's, and since
/// XXXV.5b DUST's and DUSK's; since XXXV.7 a switched-off slot's too). A column
/// of samples is never touched: a mute there is the song's own.
pub fn sidPanMuted(m: *const itf.Module, r: *const sidrig.Rig) [itf.MAX_CHANNELS]u8 {
    const mask = marked(m, r);
    var out = m.chan_pan;
    for (&out, 0..) |*p, ch| {
        if (mask >> @intCast(ch) & 1 != 0) p.* |= 128;
    }
    return out;
}

/// ... and its twin, for a project that was just opened: the same columns get
/// the bit back. All of them, not only those something drives: our player
/// takes it for a mute as soon as the column is the samples' again. 0.11.0 and
/// 0.12.0 marked fewer columns, and none that is not in here. Call BEFORE
/// Player.init.
pub fn takeBackPanMute(m: *itf.Module, r: *const sidrig.Rig) void {
    const mask = marked(m, r);
    for (&m.chan_pan, 0..) |*p, ch| {
        if (mask >> @intCast(ch) & 1 != 0) p.* &= 0x7f;
    }
}

/// Which ones: with anything on, all from where the samples end at the latest
/// (`Rig.itCap`); besides those, a parked column that holds something. An empty
/// one is silent everywhere, and a song with no slot in it stays the file it is.
fn marked(m: *const itf.Module, r: *const sidrig.Rig) u64 {
    var mask = if (r.rigChanCount() == 0) 0 else r.drivenMask() | ~@as(u64, 0) << @intCast(r.itCap());
    const parked = r.silentMask() & ~mask;
    for (0..itf.MAX_CHANNELS) |ch| {
        const bit = @as(u64, 1) << @intCast(ch);
        if (parked & bit != 0 and m.channelHasCells(ch)) mask |= bit;
    }
    return mask;
}

/// `--sid-channels` on such an `.it` alone: the bound channels only, nothing
/// else says what the others are.
pub fn clearSidPanMute(mod: *itf.Module, chans: []const u8) void {
    for (chans) |ch| {
        if (ch < itf.MAX_CHANNELS) mod.chan_pan[ch] &= 0x7f;
    }
}

/// The chip the whole document is born as where nothing says
/// otherwise: the first LIVE chip's model, else 8580 (SW content's
/// default). Boot: CLI > this; a mid-session open: this.
pub fn firstLiveModel(r: *const sidrig.Rig) ?sid_eng.Model {
    for (r.chips) |c| {
        if (c.model) |m| return @enumFromInt(@intFromEnum(m));
    }
    return null;
}

// ------------------------------------------------------------ opening

/// What a file's bytes are, sniffed from the name the host passes —
/// applyOpen's sniff, the CLI's and the dialog's one predicate.
/// `.swi` and `.wav` are IMPORTS into a Song, not Songs.
pub const Kind = enum { it, swm, zon };

pub fn kindOf(name: []const u8) ?Kind {
    if (std.ascii.endsWithIgnoreCase(name, ".it")) return .it;
    if (swmod.isModuleName(name)) return .swm;
    if (std.ascii.endsWithIgnoreCase(name, ".zon")) return .zon;
    return null;
}

/// THE RESOLVER (DESIGN-LIBDUET § 4.1): the container names its song
/// files by a spelling ("song.it", "../x.swm" — relative to the `.zon`'s
/// own directory by convention), and the library asks the HOST for
/// their bytes. The app's resolver joins and reads the filesystem; a
/// web host's is a table it pre-fetched (synchronous on purpose). The
/// bytes stay the HOST's — valid until `open` returns, never freed by
/// the library. Null = the host cannot provide them (the open fails,
/// naming the file).
pub const Resolver = struct {
    ctx: *anyopaque,
    fetch: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
};

// ----------------------------------------------------------- the Song

pub const Song = struct {
    gpa: std.mem.Allocator,

    module: ?*itf.Module = null,
    sw_module: ?*swmod.SwModule = null,
    /// THE S## ADDRESS SPACE — every slot, blank ones included, from
    /// the first frame (the slot law; s58: the space belongs to the
    /// session, never to a file).
    swi_pool: SwiPool = .{},
    /// THE RIG IS THE TRUTH (session 17): the chip inventory + channel
    /// map + DUST/DUSK slots + THE SAMPLING KNOB + the PCM width.
    /// `sid_channels`/`sid_chan_count` survive as a read-only VIEW of
    /// chip 0 for the things that still only understand one chip — the
    /// SWM export's channel list and the .it pan-disable — refreshed by
    /// `setRig`, so no mutation site keeps two representations in step.
    rig: sidrig.Rig = sidrig.Rig.init(),
    sid_channels: [3]u8 = @splat(sidrig.UNBOUND),
    sid_chan_count: usize = 0,
    /// The chip a SW module's chips are born as where the rig does not
    /// say (boot: CLI > .zon > 8580), and the keyboard's chip 0. The
    /// cockpit MODEL switch edits it, saves persist it.
    sid_model: sid_eng.Model = .mos8580,
    /// The SWM subtune the Engine binds at build.
    subtune: u8 = 0,
    /// THE SESSION CHORD TABLE (s37 follow-up, m64's catch): the
    /// duet/hybrid's own chords — what a session WITHOUT an .swm edits,
    /// jams, plays through the hybrid, saves in the .zon and hands the
    /// SWM export. With an .swm present the MODULE's table is the truth
    /// and this one is shadowed. The buffer is inline (the Song is
    /// heap-stable for its life), so the jam/hybrid chips' per-frame
    /// slice re-read is torn-safe: the pointer never moves, a torn read
    /// is one of two valid lengths (the swplayer argument). `chords`
    /// MUST point into chords_buf from `create` on.
    chords_buf: [swmod.CHORDS_CAP]u8 = @splat(0),
    chords: []u8 = &.{},
    chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    /// The project author (cockpit-editable; saved into the .zon).
    author_buf: [26]u8 = undefined,
    author_len: usize = 0,
    /// The project's own note to itself (`.comment`) — read, kept,
    /// written back. Owned.
    comment: []const u8 = "",
    /// THE BOUNCE's resting knobs (I.4d) — ride the .zon, seed the
    /// popup, written back when a bounce STARTS (the settings that
    /// rendered are the ones worth keeping).
    export_cfg: project.ExportCfg = .{},
    /// The pattern editor's channel hop (Ctrl+Left/Right) and the
    /// pattern-list hop, saved too: the stride that fits a grid is a
    /// fact about that song's layout.
    chan_hop: u8 = project.DEFAULT_CHAN_HOP,
    pat_hop: u8 = 4,
    /// Per-SID-voice MUTE (bit chip*3+voice) — a SAVED room fact that
    /// rides the `.zon` (M17 amendment, I.3b: the `.it`'s bit 7 on
    /// SID-BOUND channels is the pan-disable interchange convention —
    /// the writer sets it for foreign trackers, the loader strips it —
    /// so it cannot double as the user's mute).
    sid_mute: u16 = 0,
    /// THE ROOM (M17): the mixer's knobs — loaded from the `.zon`,
    /// edited by the mixer, saved back omit-when-virgin. The audio side
    /// (player IT-SUM, engine chips, the master chain) reads it through
    /// `room_gen`, the chan_setup_gen pattern.
    room: dsp.Room = .{},
    room_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// DUST (XIII) — THE PATCH BANK. Thirty-two slots, all of them
    /// existing from the first frame (the slot law), every blank one
    /// the DEFAULT PATCH. The audio thread reads it LIVE through a
    /// pointer, never a copy (THE STALE JAM, s44).
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    /// XIV — DUSK's K## bank, the same live-read contract.
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),
    /// THE MARKERS (XXI.d; DESIGN-LIBDUET § 5.3, ruled s125b): the sync
    /// table the event ring fires as `kind = .marker` at the row's
    /// frame. Fixed capacity and a LIVE read (the chord table's
    /// contract): the buffer never moves, the render thread reads the
    /// count through the atomic, and the editing key writes the entry
    /// FIRST and the count LAST (a torn count is one of two valid
    /// tables; a value moved under a live read can pair an old row with
    /// a new value for ONE render, which a sync marker survives). Never
    /// sorted — the player scans the table once per row.
    markers: [events.MAX_MARKERS]events.Marker = undefined,
    n_markers: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    // ---- THE CONTAINER's own facts (a `.zon` open) ----
    /// Did this document arrive as a project (or become one by a
    /// save)? The file mode's `zon_open` input.
    zon: bool = false,
    /// The container's `.name`; the FILES page's PROJECT row. Owned.
    name: []const u8 = "",
    /// The song files the container named, as it SPELLED them — labels
    /// for the host's path bookkeeping, never opened here. Owned.
    it_ref: ?[]const u8 = null,
    swm_ref: ?[]const u8 = null,
    /// Did the container spell `.it_channels` out? When it did not, the
    /// width is MEASURED off the module (IX.1) — and measured again for
    /// a song that arrives later than the container did (the boot
    /// road's `duet proj.zon song.it`).
    it_channels_declared: bool = false,
    /// The chips that had a model BEFORE the module's were adopted, by bit:
    /// a `.zon` named it. `takeSwmModels` leaves those alone.
    swm_named: u8 = 0,

    /// A bounce's SHADOW (§ 4.3): the content pointers and the pool's
    /// slice are BORROWED from the source Song; `destroy` frees only
    /// the shadow itself.
    shared: bool = false,

    /// A blank document: no files, the full S## address space, every
    /// patch the default, a virgin room. What a session is born with.
    pub fn create(gpa: std.mem.Allocator) !*Song {
        const self = try gpa.create(Song);
        errdefer gpa.destroy(self);
        // IN PLACE (XXIX.B2): every field its declared default through
        // the pointer — the two patch banks are 113 KB of one default
        // patch repeated, and `self.* = .{…}` copied a constant image of
        // them on every open
        inplace.init(self, .{ .gpa = gpa });
        self.chords = self.chords_buf[0..0];
        self.swi_pool = try SwiPool.init(gpa, &.{}, &.{});
        return self;
    }

    /// The whole document freed — the modules, the pool, the labels,
    /// the Song itself. Nothing may be bound to it any more (an Engine
    /// is torn down or destroyed first). A shadow frees only itself.
    pub fn destroy(self: *Song) void {
        const gpa = self.gpa;
        if (!self.shared) {
            if (self.module) |m| m.deinit();
            if (self.sw_module) |m| m.deinit();
            self.swi_pool.deinit(gpa);
            gpa.free(self.comment);
            gpa.free(self.name);
            if (self.it_ref) |r| gpa.free(r);
            if (self.swm_ref) |r| gpa.free(r);
        }
        gpa.destroy(self);
    }

    // ---- opening ----

    /// A document from a file's BYTES (DESIGN-LIBDUET § 4.1). `.it` and
    /// `.swm` open as the plain sessions `duet song.it` / `duet tune.swm`
    /// boot into; `.zon` opens THE CONTAINER: the project parsed, its
    /// song files fetched through `resolver` by the spellings the file
    /// carries, its bank, banks, rig, room, chords, knobs and labels
    /// taken by value. `diag` gets the refusal's words (the version
    /// gate's, the parser's first line, or which sibling failed and
    /// why). The host's flags (a typed `--sid-model`, `--sid-channels`,
    /// the loose `.swi` arguments) are applied AFTER, by the host — they
    /// are its will, not the file's.
    ///
    /// `kind` is a run-time value, so every program that calls `open`
    /// compiles all three roads — the `.zon` one's `project.parse` and
    /// `std.zon` with it. A host that only ever opens one kind calls that
    /// road instead (`openIt`, `openSwm`) and carries no other.
    pub fn open(
        gpa: std.mem.Allocator,
        bytes: []const u8,
        kind: Kind,
        resolver: ?Resolver,
        diag: ?*project.Diag,
    ) !*Song {
        if (diag) |d| d.clear();
        switch (kind) {
            .it => return openIt(gpa, bytes),
            .swm => return openSwm(gpa, bytes),
            .zon => {
                var p = try project.parse(gpa, bytes, diag);
                defer p.deinit();
                var module: ?*itf.Module = null;
                errdefer if (module) |m| m.deinit();
                var swm: ?*swmod.SwModule = null;
                errdefer if (swm) |m| m.deinit();
                if (p.it) |name| {
                    const b = fetchSibling(resolver, name, diag) orelse return error.ItRef;
                    module = itl.load(gpa, b) catch |err| {
                        if (diag) |d| d.set("failed to load {s}: {s}", .{ name, @errorName(err) });
                        return err;
                    };
                }
                if (p.swm) |name| {
                    const b = fetchSibling(resolver, name, diag) orelse return error.SwmRef;
                    swm = swmod.load(gpa, b) catch |err| {
                        if (diag) |d| d.set("failed to load {s}: {s}", .{ name, @errorName(err) });
                        return err;
                    };
                }
                // ownership moves into the Song from here (its own
                // errdefer frees them on a later failure)
                const m = module;
                module = null;
                const w = swm;
                swm = null;
                return fromProject(gpa, &p, m, w);
            },
        }
    }

    /// AN `.it`, AND NO OTHER ROAD COMPILED IN (XXIX.B3): the plain IT
    /// session `duet song.it` boots into — no chip, the PCM width the
    /// song uses — and exactly the Song `open(.it)` builds, because
    /// `open` calls this. It exists for the host that opens nothing else:
    /// through `open`'s run-time `kind`, DUET POCKET's Teensy firmware
    /// carried the `.zon` road in Debug — 1.12 MB of code and fourteen
    /// `f128` helpers its libgcc does not have, so the Debug image could
    /// not link (DESIGN-LIBDUET § 4.1, "One road per kind"). The release
    /// modes fold a constant `kind` away; Debug folds nothing.
    pub fn openIt(gpa: std.mem.Allocator, bytes: []const u8) !*Song {
        const m = try itl.load(gpa, bytes);
        errdefer m.deinit();
        const self = try create(gpa);
        self.module = m;
        // a plain IT session: no chip, the PCM width the song uses
        self.setRig(legacyRig(@splat(sidrig.UNBOUND), 0, .mos8580, m.usedChannels()));
        return self;
    }

    /// A SID-Wizard module (`.swm`/`.sws`/`.swt`/`.swq`), and no other
    /// road compiled in: the session `duet tune.swm` boots into, the
    /// module's own chips adopted — exactly the Song `open(.swm)` builds,
    /// because `open` calls this (`openIt` says why the road exists).
    pub fn openSwm(gpa: std.mem.Allocator, bytes: []const u8) !*Song {
        const sm = try swmod.load(gpa, bytes);
        errdefer sm.deinit();
        const self = try create(gpa);
        self.sw_module = sm;
        self.setRig(legacyRig(@splat(sidrig.UNBOUND), 0, .mos8580, 4));
        self.adoptSwmChips(); // X.2: the module names its own chips
        return self;
    }

    fn fetchSibling(resolver: ?Resolver, name: []const u8, diag: ?*project.Diag) ?[]const u8 {
        const r = resolver orelse {
            if (diag) |d| d.set("cannot read {s}: the host gave no resolver", .{name});
            return null;
        };
        return r.fetch(r.ctx, name) orelse {
            if (diag) |d| d.set("cannot read {s}", .{name});
            return null;
        };
    }

    /// XXI.b — TAKE THE CONTAINER: a parsed project's by-value parts
    /// into a fresh Song (applyOpen's `.zon` swap and the boot road's
    /// project block were these twenty lines twice). `module`/`swm` are
    /// the siblings the host fetched; the Song owns them from here,
    /// on failure too.
    pub fn fromProject(
        gpa: std.mem.Allocator,
        p: *const project.Project,
        module: ?*itf.Module,
        swm: ?*swmod.SwModule,
    ) !*Song {
        const self = create(gpa) catch |err| {
            if (module) |m| m.deinit();
            if (swm) |m| m.deinit();
            return err;
        };
        errdefer self.destroy();
        self.module = module;
        self.sw_module = swm;
        self.zon = true;
        // XVII — the instruments came WITH the project; this reads no
        // file and can fail only on memory
        self.swi_pool.deinit(gpa);
        self.swi_pool = .{};
        self.swi_pool = try SwiPool.fromBank(gpa, p.swi_bank);
        self.room = p.room; // the room rides the .zon (M17)
        self.sid_mute = p.sid_mute;
        self.export_cfg = p.bounce;
        @memcpy(self.chords_buf[0..p.chords_len], p.chords[0..p.chords_len]);
        self.chords = self.chords_buf[0..p.chords_len];
        swmod.computeChordBases(self.chords, &self.chord_bases);
        self.adoptDustBank(p.dust_bank); // XIII.b
        self.adoptDuskBank(p.dusk_bank); // XIV
        self.adoptMarkers(p.markers); // XXI.d — the sync table (v12)
        // THE PROJECT'S RIG, whichever version wrote the file: a v1
        // project's sid_channels + sid_model arrived as chip 0 in
        // project.buildRig, so nothing here has to know.
        self.setRig(p.rig);
        // a file that did not spell the width out gets it MEASURED
        // instead of inferred (IX.1)
        if (!p.it_channels_declared) self.adoptItChannels();
        // X.2: ... and a module in the project names its own chips,
        // keeping whatever models/pans the `.zon` declared for them
        if (self.sw_module != null) self.adoptSwmChips();
        self.chan_hop = p.chan_hop;
        self.pat_hop = p.pat_hop;
        self.subtune = 0;
        self.setAuthor(p.author);
        try self.setComment(p.comment);
        try self.setName(p.name);
        if (p.it) |f| self.it_ref = try gpa.dupe(u8, f);
        if (p.swm) |f| self.swm_ref = try gpa.dupe(u8, f);
        self.it_channels_declared = p.it_channels_declared;
        // the project's chip: the first live one's model, else the
        // content default (the boot road's derivation; the CLI's typed
        // override is the host's and lands after)
        self.sid_model = firstLiveModel(&self.rig) orelse .mos8580;
        // the save muted what is not samples, for other trackers
        if (self.module) |m| takeBackPanMute(m, &self.rig);
        return self;
    }

    /// THE BOUNCE's copy (DESIGN-LIBDUET § 4.3; SETTLED § `bare` IS A
    /// RENDER FACT): the module pointers SHARED, every by-value part
    /// copied — so a render is a pure function of the document as it
    /// stood when the job began, and nothing the session edits
    /// mid-bounce can move a sample. `bare` is the honesty switch: the
    /// song files only — a virgin room and no saved SID mutes. The
    /// shadow owns nothing it points at; `destroy` knows.
    pub fn shadow(gpa: std.mem.Allocator, src: *const Song, bare: bool) !*Song {
        const self = try gpa.create(Song);
        // IN PLACE (XXIX.B2): the small parts by value, the room and the
        // two banks copied straight across after — never a whole Song
        // built on the stack. The banks (113 KB) are what had to leave
        // the args; the room (1.9 KB) would fit under inplace.BIG, and
        // copying it straight from `src` spares one copy through them
        inplace.init(self, .{
            .gpa = gpa,
            .shared = true,
            .module = src.module,
            .sw_module = src.sw_module,
            .swi_pool = SwiPool{ .insts = src.swi_pool.insts, .names = &.{} },
            .rig = src.rig,
            .sid_channels = src.sid_channels,
            .sid_chan_count = src.sid_chan_count,
            .sid_model = src.sid_model,
            .subtune = src.subtune,
            .chords_buf = src.chords_buf,
            .export_cfg = src.export_cfg,
            .chan_hop = src.chan_hop,
            .pat_hop = src.pat_hop,
            .sid_mute = if (bare) 0 else src.sid_mute,
            .room = undefined,
            .dust_bank = undefined,
            .dusk_bank = undefined,
            .zon = src.zon,
        });
        if (bare) inplace.set(&self.room, .{}) else self.room = src.room;
        @memcpy(&self.dust_bank, &src.dust_bank);
        @memcpy(&self.dusk_bank, &src.dusk_bank);
        // the chord slice into the shadow's OWN buffer (the chips point
        // here), its bases derived from the bytes
        self.chords = self.chords_buf[0..src.chords.len];
        swmod.computeChordBases(self.chords, &self.chord_bases);
        self.adoptMarkers(src.markerSlice()); // the sync table rides a bounce too (XXI.d)
        return self;
    }

    // ---- the markers (XXI.d) ----

    /// The table as the host thread sees it (the count read once).
    pub fn markerSlice(self: *const Song) []const events.Marker {
        return self.markers[0..self.n_markers.load(.acquire)];
    }

    fn markerIndex(self: *const Song, pattern: u8, row: u16, chan: u8) ?usize {
        for (self.markerSlice(), 0..) |m, i| {
            if (m.pattern == pattern and m.row == row and m.chan == chan) return i;
        }
        return null;
    }

    /// The marker standing at a cell, if any (its value).
    pub fn markerAt(self: *const Song, pattern: u8, row: u16, chan: u8) ?u16 {
        const i = self.markerIndex(pattern, row, chan) orelse return null;
        return self.markers[i].value;
    }

    /// Set a marker (a second one at the same cell re-values it). False
    /// = the table is full. The entry lands before the count (the live
    /// read's law).
    pub fn setMarker(self: *Song, m: events.Marker) bool {
        if (self.markerIndex(m.pattern, m.row, m.chan)) |i| {
            self.markers[i] = m;
            return true;
        }
        const n = self.n_markers.load(.acquire);
        if (n >= events.MAX_MARKERS) return false;
        self.markers[n] = m;
        self.n_markers.store(n + 1, .release);
        return true;
    }

    /// Clear the marker at a cell; false = there was none. The last
    /// entry moves into the hole, then the count drops — one entry may
    /// read torn for one render (documented above).
    pub fn clearMarker(self: *Song, pattern: u8, row: u16, chan: u8) bool {
        const i = self.markerIndex(pattern, row, chan) orelse return false;
        const n = self.n_markers.load(.acquire);
        if (i + 1 < n) self.markers[i] = self.markers[n - 1];
        self.n_markers.store(n - 1, .release);
        return true;
    }

    /// The whole table at once (a `.zon` open, a shadow): clamped to
    /// the capacity, the count last.
    pub fn adoptMarkers(self: *Song, table: []const events.Marker) void {
        const n: u16 = @intCast(@min(table.len, events.MAX_MARKERS));
        @memcpy(self.markers[0..n], table[0..n]);
        self.n_markers.store(n, .release);
    }

    // ---- the rig ----

    /// THE RIG IS THE TRUTH (session 17): every mutation lands here, and
    /// the chip-0 view + the document's model follow.
    pub fn setRig(self: *Song, r: sidrig.Rig) void {
        self.rig = r;
        self.sid_channels = @splat(sidrig.UNBOUND);
        self.sid_chan_count = 0;
        for (r.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= itf.MAX_CHANNELS) continue;
                self.sid_channels[self.sid_chan_count] = ch;
                self.sid_chan_count += 1;
            }
            break; // chip 0 (the first LIVE one) is all this view holds
        }
        if (r.chips[0].model) |m| self.sid_model = @enumFromInt(@intFromEnum(m));
    }

    /// Drop every chip: an .swm open, or an .it that brought its own
    /// channel count. Parked columns keep their bytes as always.
    pub fn clearRig(self: *Song) void {
        var r = sidrig.Rig.init(); // no chips left, so the cap is the whole grid
        r.it_channels = if (self.module) |m|
            itColsOf(m, &r)
        else
            sidrig.DEFAULT_IT_CHANNELS;
        self.setRig(r);
    }

    /// THE NEW SONG'S OWN WIDTH (IX.0, m64's report: *"it does not
    /// update to what is in the IT, when I open different IT files
    /// after each other"*). The column count is a property of the
    /// FILE, so it has to be re-derived on EVERY `.it` open — it used
    /// to happen only while `template_rig` was still true, which is
    /// the FIRST open of a session and no other. The CHIPS are a
    /// different fact and stay exactly where they are: this only
    /// re-sizes the PCM side, under whatever the live rig leaves free.
    pub fn adoptItChannels(self: *Song) void {
        const m = self.module orelse return;
        var r = self.rig;
        r.setItChannels(measuredItChannels(&r, m)) catch return;
        self.setRig(r);
    }

    /// X.2 — THE FILE'S CHIPS, ADOPTED INTO THE RIG (s58, m64's ruling).
    ///
    /// **A session HAS chips; who decides how many depends on the
    /// shape.** In a duet the USER decides, and arming a chip binds its
    /// three SD columns. An SW module NAMES its own count —
    /// `sm.chips()`, the number the mixer's strips and the bounce's stem
    /// list have derived from since M18 — and DUET still chooses what
    /// each chip SOUNDS like. So the rig carries them either way: a
    /// model and a pan per chip and NO channels, which `Rig.validate`
    /// has always tolerated (an UNBOUND voice has nothing to collide
    /// with) and which `project.serialize`/`buildRig` already
    /// round-trip, so the per-chip model and pan of a `.sws` ride the
    /// `.zon` with no format change at all.
    ///
    /// Everything DERIVED stays honest by construction: `sdMask`,
    /// `sdChanCount` and `colCount` all skip unbound voices, so a
    /// file-owned chip draws no column, wires no hybrid and hides the
    /// SD-only buttons exactly as before.
    ///
    /// A model a `.zon` already declared WINS — the file's will over the
    /// default — and every chip above the module's count parks.
    pub fn adoptSwmChips(self: *Song) void {
        const sm = self.sw_module orelse return;
        self.swm_named = 0;
        for (self.rig.chips, 0..) |c, i| {
            if (c.model != null) self.swm_named |= @as(u8, 1) << @intCast(i);
        }
        self.setRig(self.rig.adoptFileChips(
            sm.chips(),
            @enumFromInt(@intFromEnum(self.sid_model)),
        ));
    }

    /// XXXIV.2e: what a file beside the module says about its chips, one model
    /// per chip (the host read it: the library opens no file). It ranks under a
    /// `.zon` that named the model and over the 8580 a chip is born as. The
    /// chips that took theirs from here come back by bit, 0 = none.
    pub fn takeSwmModels(self: *Song, models: []const sidrig.Model) u8 {
        const sm = self.sw_module orelse return 0;
        var r = self.rig;
        var took: u8 = 0;
        for (r.chips[0..sm.chips()], 0..) |*c, i| {
            const bit = @as(u8, 1) << @intCast(i);
            if (i >= models.len or self.swm_named & bit != 0) continue;
            c.model = models[i];
            took |= bit;
        }
        self.setRig(r);
        return took;
    }

    // ---- the content halves ----

    /// Replace the IT half (the file dialog's `.it` open, `+ CO-PLAY`'s
    /// guest). The old module goes; the rig is the caller's policy.
    pub fn setModule(self: *Song, m: ?*itf.Module) void {
        if (self.module) |old| old.deinit();
        self.module = m;
    }

    /// Replace the SW half the same way.
    pub fn setSwm(self: *Song, sm: ?*swmod.SwModule) void {
        if (self.sw_module) |old| old.deinit();
        self.sw_module = sm;
    }

    /// THE ADDRESS SPACE BELONGS TO THE SESSION, NOT TO THE DOCUMENT
    /// (s58, m64's report: *"when I say NEW in the project screen and
    /// jump to the SID instruments screen: empty list, and I can not
    /// import or edit any of them"*). A fresh pool: `CAP` blank slots.
    pub fn freshPool(self: *Song) void {
        self.swi_pool.deinit(self.gpa);
        self.swi_pool = SwiPool.init(self.gpa, &.{}, &.{}) catch .{};
    }

    /// XIII.b — TAKE A PROJECT'S PATCH BANK. An absent bank (`&.{}`,
    /// which is every file written before the tables existed and every
    /// one whose patches were all left blank) means 32 DEFAULT patches —
    /// exactly what a fresh document is born with. Never a pointer: the
    /// audio thread reads `dust_bank` live, and a project's arena dies
    /// with the project (THE STALE JAM).
    pub fn adoptDustBank(self: *Song, bank: []const dustm.Patch) void {
        inplace.set(&self.dust_bank, @splat(dustm.defaultPatch())); // XXIX.B2: patch by patch
        for (bank, 0..) |p, i| {
            if (i >= dustm.PATCHES) break;
            self.dust_bank[i] = p;
        }
    }

    /// XIV — TAKE A PROJECT'S K## BANK (the same contract, one bank over).
    pub fn adoptDuskBank(self: *Song, bank: []const duskm.Patch) void {
        inplace.set(&self.dusk_bank, @splat(duskm.defaultPatch())); // XXIX.B2: patch by patch
        for (bank, 0..) |p, i| {
            if (i >= duskm.PATCHES) break;
            self.dusk_bank[i] = p;
        }
    }

    // ---- the labels ----

    /// The author, or the EMPTY LITERAL when there is none — the
    /// project writer omits `.author` only when the slice IS its
    /// default (std.zon.stringify compares the slice, not the bytes),
    /// so an empty buffer slice would write `.author = ""` on every
    /// project that never had one. The CLI's save road always passed
    /// the literal; the session's used to pass the buffer.
    pub fn author(self: *const Song) []const u8 {
        return if (self.author_len == 0) "" else self.author_buf[0..self.author_len];
    }

    pub fn setAuthor(self: *Song, s: []const u8) void {
        self.author_len = @min(s.len, self.author_buf.len);
        @memcpy(self.author_buf[0..self.author_len], s[0..self.author_len]);
    }

    pub fn setComment(self: *Song, s: []const u8) !void {
        const d = try self.gpa.dupe(u8, s);
        self.gpa.free(self.comment);
        self.comment = d;
    }

    pub fn setName(self: *Song, s: []const u8) !void {
        const d = try self.gpa.dupe(u8, s);
        self.gpa.free(self.name);
        self.name = d;
    }

    /// A SAVE made this document a project (or renamed it): the
    /// container's name and the song files it now names, as the writer
    /// spelled them — so the labels agree with the file on disk.
    pub fn adoptSaved(self: *Song, name: []const u8, it_ref: ?[]const u8, swm_ref: ?[]const u8) !void {
        try self.setName(name);
        const gpa = self.gpa;
        const ir: ?[]const u8 = if (it_ref) |f| try gpa.dupe(u8, f) else null;
        errdefer if (ir) |x| gpa.free(x);
        const sr: ?[]const u8 = if (swm_ref) |f| try gpa.dupe(u8, f) else null;
        if (self.it_ref) |x| gpa.free(x);
        if (self.swm_ref) |x| gpa.free(x);
        self.it_ref = ir;
        self.swm_ref = sr;
        self.zon = true;
    }

    // ---- saving ----

    /// This document's half of a project save. The caller sets what is
    /// POLICY: the `.name` (the module's title on F10, the container's
    /// own on a migration), the `.it`/`.swm` spellings, whether the PCM
    /// width is declared, and the header comment it carries across.
    /// `swi_bank` is the pool as bodies (the app's `bankFromPool`).
    pub fn saveSpec(self: *const Song, swi_bank: []const project.SwiOut) project.SaveSpec {
        return .{
            .author = self.author(),
            .comment = self.comment,
            .swi_bank = swi_bank,
            .rig = self.rig,
            .chan_hop = self.chan_hop,
            .pat_hop = self.pat_hop,
            .room = self.room,
            .sid_mute = self.sid_mute,
            .bounce = self.export_cfg,
            .chords = self.chords,
            .dust_bank = &self.dust_bank, // XIII.b — the patches, non-blank ones only
            .dusk_bank = &self.dusk_bank, // XIV — the K## bank, same contract
            .markers = self.markerSlice(), // XXI.d — the sync table, when any
        };
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

/// The columns a project's `.it` carries muted, a bit each.
fn mutedIn(pan: [itf.MAX_CHANNELS]u8) u64 {
    var bits: u64 = 0;
    for (pan, 0..) |p, ch| {
        if (p & 128 != 0) bits |= @as(u64, 1) << @intCast(ch);
    }
    return bits;
}

test "XXXV.2, XXXV.5b: a save mutes the columns that hold no samples, and no other" {
    const m = try itf.Module.createSeeded(t.allocator, "marks");
    defer m.deinit();
    const muted = struct {
        fn of(mod: *const itf.Module, r: *const sidrig.Rig) u64 {
            const out = sidPanMuted(mod, r);
            for (out, mod.chan_pan) |o, was| std.debug.assert(o & 127 == was & 127); // the pan itself stays
            return mutedIn(out);
        }
    }.of;
    const from = struct {
        fn ch(n: u6) u64 { // CHn to CH64
            return ~@as(u64, 0) << (n - 1);
        }
    }.ch;

    // nothing on: every column is the samples'
    var r = sidrig.Rig.init();
    try t.expectEqual(0, muted(m, &r));
    // a chip, a DUST slot, a DUSK slot: from where the samples end, all of them
    r.chips[0].model = .mos8580;
    try t.expectEqual(from(53), muted(m, &r));
    r.dust[2].on = true;
    try t.expectEqual(from(49), muted(m, &r));
    r.chips[0].model = null;
    try t.expectEqual(from(49), muted(m, &r));
    r.dusk[7].on = true;
    try t.expectEqual(from(41), muted(m, &r));
    r.dust[2].on = false;
    try t.expectEqual(from(41), muted(m, &r));
    // parked again: samples again
    r.dusk[7].on = false;
    try t.expectEqual(0, muted(m, &r));

    // `--sid-channels 5,6,7` binds columns of the samples: the chip's while it
    // is on, samples when it is off
    r = sidrig.Rig.init();
    r.chips[0].chans = .{ 4, 5, 6 };
    r.chips[0].model = .mos8580;
    try t.expectEqual(from(53) | 0x70, muted(m, &r));
    r.chips[0].model = null;
    try t.expectEqual(0, muted(m, &r));

    // a co-play's chips are the module's, no column is theirs: 64 of samples
    r = sidrig.Rig.init().adoptFileChips(2, .mos8580);
    try t.expectEqual(0, muted(m, &r));
    r.dust[0].on = true;
    try t.expectEqual(from(49), muted(m, &r));

    // XXXV.7: a parked column that holds a note is muted, whatever is on; an
    // empty one is not, nor one the grid shows, nor one below CH41
    const bit = struct {
        fn ch(n: u6) u64 {
            return @as(u64, 1) << (n - 1);
        }
    }.ch;
    for ([_]usize{ 29, 41, 55 }) |ch| m.patterns[0].cells[ch] = .{ .note = 61, .ins = 1 };
    r = sidrig.Rig.init();
    try t.expectEqual(bit(42) | bit(56), muted(m, &r));
    r.it_channels = 42;
    try t.expectEqual(bit(56), muted(m, &r));
    r.it_channels = 64;
    try t.expectEqual(0, muted(m, &r));
    r = sidrig.Rig.init();
    r.dust[0].on = true; // DUSK2 parked: 0.12.0 left it
    try t.expectEqual(bit(42) | from(49), muted(m, &r));
    r = sidrig.Rig.init().adoptFileChips(1, .mos8580); // a duet's SIDs off, a module beside it
    try t.expectEqual(bit(42) | bit(56), muted(m, &r));
    r.it_channels = 52; // ... and a wide song beside one
    try t.expectEqual(0, muted(m, &r));

    // a mute of the song's own stays, with a chip and without
    for ([_]usize{ 29, 41, 55 }) |ch| m.patterns[0].cells[ch] = .{};
    r = sidrig.Rig.init();
    m.chan_pan[60] |= 128;
    m.chan_pan[2] |= 128;
    try t.expectEqual(bit(61) | bit(3), muted(m, &r));
    takeBackPanMute(m, &r);
    try t.expectEqual(bit(61) | bit(3), mutedIn(m.chan_pan));
    r.chips[0].model = .mos8580;
    try t.expectEqual(from(53) | bit(3), muted(m, &r));
}

test "XXXV.5b: a project's marks go there and back, twice, with every slot and chip on and off" {
    const gpa = t.allocator;
    const itw = @import("it/writer.zig");
    // each state is what is on: chips, DUST, DUSK
    const states = [_]struct { u4, u4, u8 }{
        .{ 0, 0, 0 },    .{ 1, 0, 0 }, .{ 0b1010, 0, 0 }, .{ 0, 2, 0 },
        .{ 0, 0, 0x80 }, .{ 1, 1, 1 }, .{ 0, 5, 0x22 },
        .{ 0, 1, 0 }, // DUST on, DUSK parked: 0.12.0 left CH41-CH48 unmarked
    };
    for (states) |on| {
        const m = try itf.Module.createSeeded(gpa, "marks");
        // a note in every home, whether something drives it or not
        for (0..itf.MAX_CHANNELS) |ch| m.patterns[0].cells[ch] = .{ .note = 61, .ins = 1 };
        m.chan_pan[4] |= 128; // a mute of his, on CH05
        m.chan_pan[9] = 100; // SURROUND
        var live = try Song.create(gpa);
        defer live.destroy();
        live.setModule(m);
        var r = live.rig;
        r.it_channels = 10;
        for (&r.chips, 0..) |*c, i| c.model = if (on[0] >> @intCast(i) & 1 != 0) .mos6581 else null;
        for (&r.dust, 0..) |*d, i| d.on = on[1] >> @intCast(i) & 1 != 0;
        for (&r.dusk, 0..) |*d, i| d.on = on[2] >> @intCast(i) & 1 != 0;
        live.setRig(r);
        const pans = m.chan_pan;
        const plain = try itw.write(gpa, m);
        defer gpa.free(plain);

        var last: ?[]u8 = null;
        defer if (last) |b| gpa.free(b);
        var doc = live;
        defer if (doc != live) doc.destroy();
        for (0..2) |_| {
            // the save, as main.zig's `projectIt` makes it
            var w = doc.module.?.*;
            w.chan_pan = sidPanMuted(doc.module.?, &doc.rig);
            const it = try itw.write(gpa, &w);
            if (last) |b| {
                defer gpa.free(b);
                try t.expectEqualSlices(u8, b, it); // the second save writes nothing new
            }
            last = it;
            // the file is the module's, but for bit 7 of the pans at $40
            try t.expectEqualSlices(u8, plain[0..0x40], it[0..0x40]);
            try t.expectEqualSlices(u8, plain[0x80..], it[0x80..]);

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            var spec = doc.saveSpec(&.{});
            spec.it = "m.it";
            spec.declare_it_channels = doc.rig.it_channels != itColsOf(doc.module.?, &doc.rig);
            const zon = try arena.allocator().dupeZ(u8, try project.serialize(arena.allocator(), spec));
            var tr = TableResolver{ .it = it, .it_name = "m.it" };
            const back = try Song.open(gpa, zon, .zon, tr.resolver(), null);
            if (doc != live) doc.destroy();
            doc = back;
            // his mute, and nothing else: also where nothing plays now
            try t.expectEqualSlices(u8, &pans, &doc.module.?.chan_pan);
            try t.expectEqual(live.rig.it_channels, doc.rig.it_channels);
            // what is parked is marked, whatever is on
            try t.expectEqual(doc.rig.notSamples() | 1 << 4, mutedIn(sidPanMuted(doc.module.?, &doc.rig)));
        }
    }
}

/// What 0.11.0 and 0.12.0 marked, word for word: theirs were fewer.
const OldMarks = struct {
    fn v0_11(r: *const sidrig.Rig) u64 {
        var bits: u64 = 0;
        for (r.chips) |c| for (c.chans) |ch| {
            if (ch < itf.MAX_CHANNELS and (c.model != null or ch >= r.itCap())) bits |= @as(u64, 1) << @intCast(ch);
        };
        return bits;
    }
    fn v0_12(r: *const sidrig.Rig) u64 {
        if (r.rigChanCount() == 0) return 0;
        return r.sdMask() | ~@as(u64, 0) << @intCast(r.itCap());
    }
};

test "XXXV.7: a file with the marks of 0.11.0 or 0.12.0 opens with every one of them taken back" {
    const gpa = t.allocator;
    const itw = @import("it/writer.zig");
    for ([_]*const fn (*const sidrig.Rig) u64{ OldMarks.v0_11, OldMarks.v0_12 }) |marks| {
        const Case = struct { chips: u4 = 0, dust: u4 = 0, dusk: u8 = 0, swm: bool = false, low: bool = false, wide: u8 = 4 };
        for ([_]Case{
            .{},
            .{ .chips = 1 },
            .{ .chips = 0b1010 },
            .{ .dust = 1 },
            .{ .dusk = 4 },
            .{ .chips = 15, .dust = 15, .dusk = 0xFF },
            .{ .chips = 1, .low = true }, // on CH05-CH07
            .{ .low = true },
            .{ .swm = true },
            .{ .swm = true, .wide = 52 },
            .{ .chips = 1, .wide = 50 },
            .{ .dust = 2, .wide = 45 },
        }) |on| {
            const m = try itf.Module.createSeeded(gpa, "old");
            const doc = try Song.create(gpa);
            defer doc.destroy();
            doc.setModule(m);
            for (0..itf.MAX_CHANNELS) |ch| m.patterns[0].cells[ch] = .{ .note = 61, .ins = 1 };
            m.chan_pan[1] |= 128; // the song's own mute
            var r = doc.rig;
            if (on.low) r.chips[0].chans = .{ 4, 5, 6 };
            for (&r.chips, 0..) |*c, i| c.model = if (on.chips >> @intCast(i) & 1 != 0) .mos8580 else null;
            for (&r.dust, 0..) |*d, i| d.on = on.dust >> @intCast(i) & 1 != 0;
            for (&r.dusk, 0..) |*d, i| d.on = on.dusk >> @intCast(i) & 1 != 0;
            r.it_channels = on.wide;
            if (on.swm) {
                doc.setSwm(try swmod.createTemplate(gpa, 2));
                r = r.adoptFileChips(2, .mos8580);
            }
            try r.validate();
            doc.setRig(r);
            const pans = m.chan_pan;
            for (&m.chan_pan, 0..) |*p, ch| if (marks(&r) >> @intCast(ch) & 1 != 0) {
                p.* |= 128;
            };
            const it = try itw.write(gpa, m);
            defer gpa.free(it);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            var spec = doc.saveSpec(&.{});
            spec.it = "m.it";
            spec.declare_it_channels = true;
            var tr = TableResolver{ .it = it, .it_name = "m.it" };
            if (on.swm) {
                spec.swm = "m.sws";
                tr.swm = try @import("sid/swwriter.zig").write(arena.allocator(), doc.sw_module.?);
                tr.swm_name = "m.sws";
            }
            const zon = try arena.allocator().dupeZ(u8, try project.serialize(arena.allocator(), spec));
            const back = try Song.open(gpa, zon, .zon, tr.resolver(), null);
            defer back.destroy();
            try t.expectEqual(r.it_channels, back.rig.it_channels);
            try t.expectEqualSlices(u8, &pans, &back.module.?.chan_pan);
        }
    }
}

test "XXXV.7: a co-play's width - a song that goes past CH52 fills the grid, a parked SID's notes do not widen it" {
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "wide");
    defer m.deinit();
    m.patterns[0].cells[9] = .{ .note = 61, .ins = 1 };
    var r = sidrig.Rig.init().adoptFileChips(1, .mos8580);
    try t.expectEqual(@as(u8, 10), itColsOf(m, &r));
    m.patterns[0].cells[55] = .{ .note = 61, .ins = 1 }; // CH56, with a gap before it
    try t.expectEqual(@as(u8, 52), itColsOf(m, &r));
    r.it_channels = 52;
    try t.expectEqual(0, r.silentMask());
    // the SIDs of a duet switched off, then the module: the width it had is not
    // what the notes say, so a save spells it out
    r.it_channels = 10;
    try t.expect(r.it_channels != itColsOf(m, &r));
    try t.expect(r.silentMask() >> 55 & 1 != 0);
}

test "song: a fresh document is the full S## address space, the default banks, a virgin room" {
    const gpa = t.allocator;
    const s = try Song.create(gpa);
    defer s.destroy();
    try t.expectEqual(SwiPool.CAP, s.swi_pool.insts.len);
    try t.expectEqual(@as(usize, 0), s.swi_pool.count());
    try t.expectEqual(@as(usize, 0), s.chords.len);
    try t.expect(s.chords.ptr == &s.chords_buf);
    try t.expect(s.dust_bank[31].isBlank());
    try t.expectEqual(@as(usize, 0), s.rig.activeCount());
    try t.expect(!s.zon);
}

test "XXIX.B2: the Song built in place is its own default literal, field by field — and so is its shadow" {
    // THE PIN (src/inplace.zig): `create` against the struct's literal,
    // garbage under the reference so a field the in-place road forgot
    // cannot match by luck. The two fields `create` DERIVES (the pool it
    // allocates, the chord slice into its own buffer) are handed across
    // and checked on their own.
    const gpa = t.allocator;
    const a = try Song.create(gpa);
    defer a.destroy();
    const b = try gpa.create(Song);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(b), 0xA5);
    b.* = .{ .gpa = gpa };
    b.chords = a.chords;
    b.swi_pool = a.swi_pool;
    try t.expect(a.chords.ptr == &a.chords_buf);
    try inplace.expectSame(Song, a, b);

    // ... a refilled bank is the default bank again, patch by patch
    a.dust_bank[3].amp = 1;
    a.dusk_bank[30].sample = 7;
    a.adoptDustBank(&.{});
    a.adoptDuskBank(&.{});
    try inplace.expectSame(Song, a, b);

    // ... and the shadow is the literal the old road built by value.
    // EVERY field it copies gets a value no default gives it first, or
    // a dropped copy would read back the default and pass.
    a.module = try itf.Module.createSeeded(gpa, "shadow-pin");
    a.sw_module = try swmod.createTemplate(gpa, 1);
    a.setRig(legacyRig(.{ 4, 5, 6 }, 3, .mos6581, 4));
    a.sid_model = .mos6581;
    a.subtune = 3;
    a.chords_buf[0] = 0x0C;
    a.chords_buf[1] = 0x7E;
    a.chords = a.chords_buf[0..2];
    a.export_cfg.seconds = 42;
    a.export_cfg.stems_len = 2;
    a.chan_hop = project.DEFAULT_CHAN_HOP + 3;
    a.pat_hop = 9;
    a.sid_mute = 0b101;
    a.room.master.fader.db = -6;
    a.dust_bank[5].amp = 9;
    a.dusk_bank[6].sample = 2;
    a.zon = true;
    try t.expect(a.setMarker(.{ .pattern = 2, .chan = 3, .row = 7, .value = 9 }));
    const Ref = struct {
        /// the shadow `shadow` built by value until XXIX.B2, plus what it
        /// derives after (the chord slice, the bases, the markers)
        fn build(r: *Song, src: *const Song, sh_: *const Song, bare: bool) void {
            r.* = .{
                .gpa = src.gpa,
                .shared = true,
                .module = src.module,
                .sw_module = src.sw_module,
                .swi_pool = .{ .insts = src.swi_pool.insts, .names = &.{} },
                .rig = src.rig,
                .sid_channels = src.sid_channels,
                .sid_chan_count = src.sid_chan_count,
                .sid_model = src.sid_model,
                .subtune = src.subtune,
                .chords_buf = src.chords_buf,
                .export_cfg = src.export_cfg,
                .chan_hop = src.chan_hop,
                .pat_hop = src.pat_hop,
                .sid_mute = if (bare) 0 else src.sid_mute,
                .room = if (bare) .{} else src.room,
                .dust_bank = src.dust_bank,
                .dusk_bank = src.dusk_bank,
                .zon = src.zon,
            };
            r.chords = sh_.chords; // the slice into the shadow's OWN buffer
            swmod.computeChordBases(src.chords, &r.chord_bases);
            r.adoptMarkers(src.markerSlice());
        }
    };
    for ([_]bool{ false, true }) |bare| {
        const sh = try Song.shadow(gpa, a, bare);
        defer sh.destroy();
        @memset(std.mem.asBytes(b), 0xA5);
        Ref.build(b, a, sh, bare);
        try t.expect(sh.chords.ptr == &sh.chords_buf);
        try t.expectEqualSlices(events.Marker, a.markerSlice(), sh.markerSlice());
        try inplace.expectSame(Song, sh, b);
    }
}

test "song: open(.it) is the plain IT session — no chip, the song's own width" {
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "song-test");
    const bytes = try @import("it/writer.zig").write(gpa, m);
    m.deinit();
    defer gpa.free(bytes);
    const s = try Song.open(gpa, bytes, .it, null, null);
    defer s.destroy();
    try t.expect(s.module != null);
    try t.expectEqual(@as(usize, 0), s.rig.activeCount());
    try t.expectEqual(@as(usize, 0), s.sid_chan_count);
    try t.expectEqual(sid_eng.Model.mos8580, s.sid_model);
}

/// An IT module and the one it should equal, as far as anything can
/// see them: the writer's bytes, plus the three header facts the writer
/// never reads — the two tracker stamps, and the pattern count the file
/// DECLARED, which `patternSpan()` plays by.
fn expectSameModule(gpa: std.mem.Allocator, got: *const itf.Module, want: *const itf.Module) !void {
    const itw = @import("it/writer.zig");
    const g = try itw.write(gpa, got);
    defer gpa.free(g);
    const w = try itw.write(gpa, want);
    defer gpa.free(w);
    try t.expectEqualSlices(u8, w, g);
    try t.expectEqual(want.cwtv, got.cwtv);
    try t.expectEqual(want.cmwt, got.cmwt);
    try t.expectEqual(want.declared_patterns, got.declared_patterns);
}

/// A SID-Wizard module and the one it should equal, by the writer's bytes.
fn expectSameSwm(gpa: std.mem.Allocator, got: *const swmod.SwModule, want: *const swmod.SwModule) !void {
    const sww = @import("sid/swwriter.zig");
    const g = try sww.write(gpa, got);
    defer gpa.free(g);
    const w = try sww.write(gpa, want);
    defer gpa.free(w);
    try t.expectEqualSlices(u8, w, g);
}

/// Every field of `got` but the five a plain open sets (the two modules,
/// the rig and its chip-0 view, `sid_channels` + `sid_chan_count`) is a
/// FRESH document's: by its bits (THE PIN's walk, `inplace.expectSame`,
/// which skips what is declared `undefined`), the pool and the chord
/// slice by value, since two documents own two of each. The caller pins
/// the five itself. Nothing here calls `open`, so a road that writes one
/// field too many fails it.
fn expectFreshElsewhere(gpa: std.mem.Allocator, got: *const Song) !void {
    const fresh = try Song.create(gpa);
    defer fresh.destroy();
    try t.expectEqualDeep(fresh.swi_pool.insts, got.swi_pool.insts);
    try t.expectEqualDeep(fresh.swi_pool.names, got.swi_pool.names);
    try t.expect(got.chords.ptr == &got.chords_buf);
    const c = try gpa.create(Song);
    defer gpa.destroy(c); // the scratch copy owns nothing: never `c.destroy()`
    @memcpy(std.mem.asBytes(c), std.mem.asBytes(got));
    c.module = fresh.module;
    c.sw_module = fresh.sw_module;
    c.rig = fresh.rig;
    c.sid_channels = fresh.sid_channels;
    c.sid_chan_count = fresh.sid_chan_count;
    c.swi_pool = fresh.swi_pool;
    c.chords = fresh.chords.ptr[0..got.chords.len];
    try inplace.expectSame(Song, c, fresh);
}

test "XXIX.B3: openIt is the plain IT session and nothing else — the loader's module, no chip, the song's own width" {
    const gpa = t.allocator;
    // Two songs, because the tree has two width laws and they agree on
    // any song with a cell: `usedChannels` (the road's: an empty song is
    // MIN_CHANNELS, 4 wide) and `itColsOf` (an empty song is
    // DEFAULT_IT_CHANNELS). Until s177 that default was 8 and the empty
    // song told the two laws apart; since s177 both say 4, so the empty
    // case pins only the width itself. The 10-wide one tells the road
    // from the rig's own default (also 4).
    for ([_]struct { cell_chan: ?usize, width: u8 }{
        .{ .cell_chan = 9, .width = 10 }, // row 0, channel 10
        .{ .cell_chan = null, .width = 4 }, // nothing typed in
        // 52 until XXXV.7, with no chip in sight: CH53-CH64 were off the grid
        .{ .cell_chan = 63, .width = 64 },
    }) |case| {
        const src = try itf.Module.createSeeded(gpa, "b3-it");
        if (case.cell_chan) |ch| src.patterns[0].cells[ch] = .{ .note = 60, .ins = 1 };
        const bytes = try @import("it/writer.zig").write(gpa, src);
        src.deinit();
        defer gpa.free(bytes);
        const s = try Song.openIt(gpa, bytes);
        defer s.destroy();
        // the module is what the loader makes of the bytes, and the only one
        const ref = try itl.load(gpa, bytes);
        defer ref.deinit();
        try expectSameModule(gpa, s.module.?, ref);
        try t.expect(s.sw_module == null);
        // no chip, and the PCM width the song uses
        try t.expectEqual(@as(usize, case.width), ref.usedChannels());
        var rig = sidrig.Rig.init();
        rig.it_channels = case.width;
        try inplace.expectSame(sidrig.Rig, &s.rig, &rig);
        try t.expectEqual(case.width, s.rig.it_channels);
        try t.expectEqual(@as(usize, 0), s.rig.activeCount());
        try t.expectEqual(@as(usize, 0), s.sid_chan_count);
        try t.expectEqualSlices(u8, &@as([3]u8, @splat(sidrig.UNBOUND)), &s.sid_channels);
        // a plain session, not a container: the content default chip, no
        // chords, the whole S## address space and every slot of it blank
        try t.expectEqual(sid_eng.Model.mos8580, s.sid_model);
        try t.expect(!s.zon);
        try t.expectEqual(@as(usize, 0), s.chords.len);
        try t.expectEqual(SwiPool.CAP, s.swi_pool.insts.len);
        try t.expectEqual(@as(usize, 0), s.swi_pool.count());
        try expectFreshElsewhere(gpa, s);
    }
}

test "XXIX.B3: openSwm is the plain SID-Wizard session and nothing else — the loader's module, the module's own chips" {
    const gpa = t.allocator;
    const sm = try swmod.createTemplate(gpa, 2); // a .sws: two chips
    const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
    sm.deinit(); // frees the module AND itself (GOTCHAS § Zig 0.15)
    defer gpa.free(bytes);
    const s = try Song.openSwm(gpa, bytes);
    defer s.destroy();
    const ref = try swmod.load(gpa, bytes);
    defer ref.deinit();
    try expectSameSwm(gpa, s.sw_module.?, ref);
    try t.expect(s.module == null);
    // the module names its chips: two, live at the content default
    // (8580), on no channel; four PCM columns
    try t.expectEqual(@as(usize, 2), ref.chips());
    var rig = sidrig.Rig.init();
    for (&rig.chips) |*c| c.chans = @splat(sidrig.UNBOUND);
    rig.chips[0].model = .mos8580;
    rig.chips[1].model = .mos8580;
    rig.it_channels = 4;
    try inplace.expectSame(sidrig.Rig, &s.rig, &rig);
    try t.expectEqual(@as(usize, 2), s.rig.activeCount());
    try t.expectEqual(@as(usize, 0), s.sid_chan_count);
    try t.expectEqualSlices(u8, &@as([3]u8, @splat(sidrig.UNBOUND)), &s.sid_channels);
    try t.expectEqual(sid_eng.Model.mos8580, s.sid_model);
    try t.expect(!s.zon);
    try t.expectEqual(@as(usize, 0), s.chords.len);
    try t.expectEqual(SwiPool.CAP, s.swi_pool.insts.len);
    try t.expectEqual(@as(usize, 0), s.swi_pool.count());
    try expectFreshElsewhere(gpa, s);
}

/// THE DISPATCH GUARD's comparison: two Songs opened from the same bytes
/// are the same document, the modules as `expectSameModule` /
/// `expectSameSwm` see them, the pool by value and every other field by
/// its bits. Two opens own two of everything, so the owned pointers are
/// taken from `want` on a scratch copy of `got` before the walk.
fn expectSameDocument(gpa: std.mem.Allocator, got: *const Song, want: *const Song) !void {
    try t.expectEqual(want.module == null, got.module == null);
    if (got.module) |gm| try expectSameModule(gpa, gm, want.module.?);
    try t.expectEqual(want.sw_module == null, got.sw_module == null);
    if (got.sw_module) |gm| try expectSameSwm(gpa, gm, want.sw_module.?);
    try t.expectEqualDeep(want.swi_pool.insts, got.swi_pool.insts);
    try t.expectEqualDeep(want.swi_pool.names, got.swi_pool.names);
    try t.expect(got.chords.ptr == &got.chords_buf);
    try t.expect(want.chords.ptr == &want.chords_buf);
    const c = try gpa.create(Song);
    defer gpa.destroy(c); // the scratch copy owns nothing: never `c.destroy()`
    @memcpy(std.mem.asBytes(c), std.mem.asBytes(got));
    c.module = want.module;
    c.sw_module = want.sw_module;
    c.swi_pool = want.swi_pool;
    c.chords = want.chords.ptr[0..got.chords.len];
    try inplace.expectSame(Song, c, want);
}

test "XXIX.B3: open's .it/.swm arms add nothing to the road — open(.it) IS openIt, open(.swm) IS openSwm" {
    // THE DISPATCH GUARD. `open` calls the roads, so the two sides run
    // the same code and a defect INSIDE a road sits on both: what a road
    // builds is pinned by the two fact tests above. This one fails when
    // `open`'s own arm does anything besides call its road.
    const gpa = t.allocator;
    {
        const m = try itf.Module.createSeeded(gpa, "b3-it");
        const bytes = try @import("it/writer.zig").write(gpa, m);
        m.deinit();
        defer gpa.free(bytes);
        const got = try Song.openIt(gpa, bytes);
        defer got.destroy();
        const want = try Song.open(gpa, bytes, .it, null, null);
        defer want.destroy();
        try expectSameDocument(gpa, got, want);
        // a refusal is the same refusal, and nothing is held (the leak gate)
        try t.expectError(error.NotAnItFile, Song.openIt(gpa, bytes[1..]));
        try t.expectError(error.NotAnItFile, Song.open(gpa, bytes[1..], .it, null, null));
    }
    {
        const sm = try swmod.createTemplate(gpa, 2);
        const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
        sm.deinit(); // frees the module AND itself (GOTCHAS § Zig 0.15)
        defer gpa.free(bytes);
        const got = try Song.openSwm(gpa, bytes);
        defer got.destroy();
        const want = try Song.open(gpa, bytes, .swm, null, null);
        defer want.destroy();
        try expectSameDocument(gpa, got, want);
        try t.expectError(error.BadMagic, Song.openSwm(gpa, bytes[1..]));
        try t.expectError(error.BadMagic, Song.open(gpa, bytes[1..], .swm, null, null));
    }
}

/// One open and one close through `road`, for the allocation-failure walk.
fn openAndClose(gpa: std.mem.Allocator, bytes: []const u8, road: enum { open_it, it, open_swm, swm }) !void {
    const s = switch (road) {
        .open_it => try Song.open(gpa, bytes, .it, null, null),
        .it => try Song.openIt(gpa, bytes),
        .open_swm => try Song.open(gpa, bytes, .swm, null, null),
        .swm => try Song.openSwm(gpa, bytes),
    };
    s.destroy();
}

test "XXIX.B3: every road gives back all it took when an allocation fails — the loader's module included" {
    // `std.testing.checkAllAllocationFailures` fails each allocation in
    // turn and counts the bytes: an `OutOfMemory` anywhere must leave
    // nothing held, in any build mode. It is what pins the roads'
    // `errdefer m.deinit()` / `errdefer sm.deinit()`, which only run
    // when `create` fails after a load succeeded.
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "b3-oom");
    const it_bytes = try @import("it/writer.zig").write(gpa, m);
    m.deinit();
    defer gpa.free(it_bytes);
    const sm = try swmod.createTemplate(gpa, 2);
    const swm_bytes = try @import("sid/swwriter.zig").write(gpa, sm);
    sm.deinit(); // frees the module AND itself (GOTCHAS § Zig 0.15)
    defer gpa.free(swm_bytes);
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ it_bytes, .it });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ it_bytes, .open_it });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ swm_bytes, .swm });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ swm_bytes, .open_swm });
}

/// A resolver over a two-entry table — the web host's shape (§ 9).
const TableResolver = struct {
    it: ?[]const u8 = null,
    it_name: []const u8 = "",
    swm: ?[]const u8 = null,
    swm_name: []const u8 = "",
    asked: usize = 0,
    fn fetch(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *TableResolver = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        if (std.mem.eql(u8, name, self.it_name)) return self.it;
        if (std.mem.eql(u8, name, self.swm_name)) return self.swm;
        return null;
    }
    fn resolver(self: *TableResolver) Resolver {
        return .{ .ctx = self, .fetch = fetch };
    }
};

test "song: open(.zon) takes the container by value and asks the resolver by the SPELLING" {
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "zon-test");
    const it_bytes = try @import("it/writer.zig").write(gpa, m);
    m.deinit();
    defer gpa.free(it_bytes);
    var tr = TableResolver{ .it = it_bytes, .it_name = "../x/song.it" };
    const zon =
        \\.{ .version = 11, .name = "Named", .author = "m64", .comment = "note",
        \\   .it = "../x/song.it", .it_channels = 5,
        \\   .sids = .{ .{ .model = "6581", .channels = .{ 6, 7, 8 } } },
        \\   .chan_hop = 2, .chords = .{ 12, 16, 126, 127 },
        \\   .mixer = .{ .sid_mute = .{ .{ .chip = 1, .voice = 2 } } } }
    ;
    var diag: project.Diag = .{};
    const s = try Song.open(gpa, zon, .zon, tr.resolver(), &diag);
    defer s.destroy();
    try t.expectEqual(@as(usize, 1), tr.asked);
    try t.expect(s.zon);
    try t.expect(s.module != null);
    try t.expectEqualStrings("Named", s.name);
    try t.expectEqualStrings("m64", s.author());
    try t.expectEqualStrings("note", s.comment);
    try t.expectEqualStrings("../x/song.it", s.it_ref.?); // the spelling, for the host
    try t.expectEqual(@as(u8, 5), s.rig.it_channels); // declared: kept, not measured
    try t.expectEqual(@as(usize, 3), s.sid_chan_count);
    try t.expectEqual(@as(u8, 5), s.sid_channels[0]); // 0-based
    try t.expectEqual(sid_eng.Model.mos6581, s.sid_model); // the first live chip's
    try t.expectEqual(@as(u8, 2), s.chan_hop);
    try t.expectEqual(@as(usize, 4), s.chords.len);
    try t.expect(s.chords.ptr == &s.chords_buf);
    try t.expectEqual(@as(u16, 0b010), s.sid_mute);
    // the pan-disable bit is cleared on the bound columns (the interchange convention)
    try t.expect(s.module.?.chan_pan[5] & 0x80 == 0);
    try t.expectEqual(@as(usize, 0), diag.note().len);

    // a sibling the host cannot provide fails NAMING it — no half-open Song
    var none = TableResolver{ .it_name = "other.it" };
    try t.expectError(error.ItRef, Song.open(gpa, zon, .zon, none.resolver(), &diag));
    try t.expect(std.mem.indexOf(u8, diag.note(), "../x/song.it") != null);
}

test "song: the shadow copies the by-value parts, shares the pointers, and bare strips the room" {
    const gpa = t.allocator;
    const src = try Song.create(gpa);
    defer src.destroy();
    src.module = try itf.Module.createSeeded(gpa, "shadow-test");
    src.room.master.fader.db = -6;
    src.sid_mute = 0b101;
    src.chords_buf[0] = 0x0C;
    src.chords_buf[1] = 0x7E;
    src.chords = src.chords_buf[0..2];
    swmod.computeChordBases(src.chords, &src.chord_bases);
    src.rig.chips[0].model = .mos8580;

    const sh = try Song.shadow(gpa, src, false);
    defer sh.destroy();
    try t.expect(sh.shared);
    try t.expect(sh.module == src.module);
    try t.expect(sh.swi_pool.insts.ptr == src.swi_pool.insts.ptr);
    try t.expectEqual(@as(f32, -6), sh.room.master.fader.db);
    try t.expectEqual(@as(u16, 0b101), sh.sid_mute);
    try t.expect(sh.chords.ptr == &sh.chords_buf); // its OWN buffer
    try t.expectEqualSlices(u8, src.chords, sh.chords);
    try t.expectEqual(@as(usize, 1), sh.rig.activeCount());
    // the source may move on; the shadow does not
    src.room.master.fader.db = 0;
    try t.expectEqual(@as(f32, -6), sh.room.master.fader.db);

    const bare = try Song.shadow(gpa, src, true);
    defer bare.destroy();
    try t.expectEqual(@as(u16, 0), bare.sid_mute);
    try t.expectEqual(@as(f32, 0), bare.room.master.fader.db);
    try t.expect(bare.chords.len == 2); // chords are SONG data, not room
}

test "XXXIV.2e: a file beside the module fills the chips no .zon named, and only those" {
    const gpa = t.allocator;
    const M = sidrig.Model;
    for (1..5) |n| {
        const sm = try swmod.createTemplate(gpa, n);
        const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
        sm.deinit();
        defer gpa.free(bytes);
        const s = try Song.openSwm(gpa, bytes);
        defer s.destroy();
        const all = [_]M{ .mos6581, .mos8580, .mos6581, .mos6581 };
        try t.expectEqual((@as(u8, 1) << @intCast(n)) - 1, s.takeSwmModels(&all));
        for (s.rig.chips, 0..) |c, i|
            try t.expectEqual(if (i < n) @as(?M, all[i]) else null, c.model);
        try t.expectEqual(sid_eng.Model.mos6581, s.sid_model); // the keyboard's chip follows
        try t.expectEqual(@as(usize, 0), s.sid_chan_count); // ... and no column appears
    }
    // a .zon that names chip 1 and not chip 2
    const sm = try swmod.createTemplate(gpa, 2);
    const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
    sm.deinit();
    defer gpa.free(bytes);
    var tr = TableResolver{ .it = bytes, .it_name = "x.sws" };
    const zon =
        \\.{ .version = 11, .swm = "x.sws",
        \\   .sids = .{ .{ .model = "8580" }, .{ .pan = -20 } } }
    ;
    const s = try Song.open(gpa, zon, .zon, tr.resolver(), null);
    defer s.destroy();
    try t.expectEqual(@as(u8, 0b10), s.takeSwmModels(&.{ .mos6581, .mos6581 }));
    try t.expectEqual(@as(?M, .mos8580), s.rig.chips[0].model);
    try t.expectEqual(@as(?M, .mos6581), s.rig.chips[1].model);
    try t.expectEqual(@as(i8, -20), s.rig.chips[1].pan);
    // no module, nothing to take
    const none = try Song.create(gpa);
    defer none.destroy();
    try t.expectEqual(@as(u8, 0), none.takeSwmModels(&.{.mos6581}));
    try t.expectEqual(@as(usize, 0), none.rig.activeCount());
}

test "song: setRig keeps the chip-0 view and the model in step" {
    const gpa = t.allocator;
    const s = try Song.create(gpa);
    defer s.destroy();
    s.setRig(templateRig(.mos6581));
    try t.expectEqual(@as(usize, 3), s.sid_chan_count);
    try t.expectEqual(sidrig.homeChans(0)[0], s.sid_channels[0]);
    try t.expectEqual(sid_eng.Model.mos6581, s.sid_model);
    s.clearRig();
    try t.expectEqual(@as(usize, 0), s.sid_chan_count);
    try t.expectEqual(sidrig.DEFAULT_IT_CHANNELS, s.rig.it_channels);
}

test "song: the markers — set re-values, clear moves the last down, the count lands last, a shadow copies the table" {
    const gpa = t.allocator;
    const s = try Song.create(gpa);
    defer s.destroy();
    try t.expectEqual(@as(usize, 0), s.markerSlice().len);
    try t.expect(s.setMarker(.{ .pattern = 1, .row = 8, .chan = 2, .value = 100 }));
    try t.expect(s.setMarker(.{ .pattern = 1, .row = 16, .chan = 2, .value = 200 }));
    try t.expect(s.setMarker(.{ .pattern = 1, .row = 8, .chan = 2, .value = 111 })); // re-value
    try t.expectEqual(@as(usize, 2), s.markerSlice().len);
    try t.expectEqual(@as(?u16, 111), s.markerAt(1, 8, 2));
    try t.expectEqual(@as(?u16, null), s.markerAt(1, 8, 3));
    try t.expect(s.clearMarker(1, 8, 2));
    try t.expect(!s.clearMarker(1, 8, 2));
    try t.expectEqual(@as(usize, 1), s.markerSlice().len);
    try t.expectEqual(@as(?u16, 200), s.markerAt(1, 16, 2));
    // full: the 257th is refused, the table intact
    var i: u16 = 0;
    while (s.markerSlice().len < events.MAX_MARKERS) : (i += 1)
        try t.expect(s.setMarker(.{ .pattern = 2, .row = i, .chan = 0, .value = i }));
    try t.expect(!s.setMarker(.{ .pattern = 3, .row = 0, .chan = 0, .value = 1 }));
    try t.expectEqual(events.MAX_MARKERS, s.markerSlice().len);
    // a shadow carries the table by value
    const sh = try Song.shadow(gpa, s, false);
    defer sh.destroy();
    try t.expectEqual(events.MAX_MARKERS, sh.markerSlice().len);
    try t.expectEqual(@as(?u16, 200), sh.markerAt(1, 16, 2));
}

test "XXXIV.2h: a project around a lone module holds everything the song has, there and back" {
    const gpa = t.allocator;
    const sww = @import("sid/swwriter.zig");
    for (1..5) |chips| {
        const sm = try swmod.createTemplate(gpa, @intCast(chips));
        const module = blk: {
            defer sm.deinit();
            break :blk try sww.write(gpa, sm);
        };
        defer gpa.free(module);
        const a = try Song.openSwm(gpa, module);
        defer a.destroy();
        // a value no default has, in every field a project keeps
        var r = a.rig;
        for (r.chips[0..chips], 0..) |*c, i| {
            c.model = if (i % 2 == 0) .mos6581 else .mos8580;
            c.pan = @intCast(@as(i32, @intCast(i)) * 20 - 35);
        }
        r.quality = .resample;
        a.setRig(r);
        a.setAuthor("somebody");
        try a.setComment("a note to itself");
        a.room.master.fader = .{ .on = true, .db = -6 };
        a.room.master.eq = .{ .on = true, .lo_db = 3 };
        a.room.comp.on = true;
        a.room.lim.ceil_db = -2;
        a.room.chips[chips - 1].fader = .{ .on = true, .db = 2 };
        a.room.chip_send[chips - 1] = .{ 40, 30, 20, 10 };
        a.room.fx.reverb.on = true;
        a.room.fx.delay.fdbk = 71;
        a.sid_mute = @as(u16, 0b101) << @intCast((chips - 1) * 3);
        a.export_cfg = .{ .seconds = 42, .fade = 3, .bare = true, .float32 = true, .write = 2, .stems_len = 1 };
        a.export_cfg.stems[0] = 1;
        @memcpy(a.chords_buf[0..4], &[_]u8{ 0, 4, 7, 126 });
        a.chords = a.chords_buf[0..4];
        swmod.computeChordBases(a.chords, &a.chord_bases);
        a.chan_hop = project.DEFAULT_CHAN_HOP + 1;
        a.pat_hop = 7;
        a.adoptMarkers(&.{ .{ .pattern = 1, .row = 2, .chan = 3, .value = 4 }, .{ .pattern = 5, .row = 6, .chan = 7, .value = 8 } });

        const Files = struct {
            swm: []const u8,
            fn fetch(ctx: *anyopaque, name: []const u8) ?[]const u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return if (std.mem.eql(u8, name, "x.swm")) self.swm else null;
            }
        };
        var files = Files{ .swm = module };
        const saved = struct {
            fn f(s: *const Song) ![]u8 {
                var spec = s.saveSpec(&.{});
                spec.name = "x";
                spec.swm = "x.swm";
                return project.serialize(t.allocator, spec);
            }
        }.f;
        const zon = try saved(a);
        defer gpa.free(zon);
        const b = try Song.open(gpa, zon, .zon, .{ .ctx = &files, .fetch = Files.fetch }, null);
        defer b.destroy();

        try t.expect(b.module == null and b.zon);
        try expectSameSwm(gpa, b.sw_module.?, a.sw_module.?);
        try t.expectEqualDeep(a.rig.chips, b.rig.chips);
        try t.expectEqual(a.rig.quality, b.rig.quality);
        try t.expectEqual(@as(usize, 0), b.sid_chan_count); // its chips bind no column
        try t.expectEqualDeep(a.room, b.room);
        try t.expectEqual(a.sid_mute, b.sid_mute);
        try t.expectEqualDeep(a.export_cfg, b.export_cfg);
        try t.expectEqualSlices(u8, a.chords, b.chords);
        try t.expectEqual(a.chan_hop, b.chan_hop);
        try t.expectEqual(a.pat_hop, b.pat_hop);
        try t.expectEqualSlices(events.Marker, a.markerSlice(), b.markerSlice());
        try t.expectEqualStrings("somebody", b.author());
        try t.expectEqualStrings("a note to itself", b.comment);
        try t.expectEqualStrings("x", b.name);
        // ... and saved again it is the same file
        const again = try saved(b);
        defer gpa.free(again);
        try t.expectEqualStrings(zon, again);
    }
}
