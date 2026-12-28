//! `Song`, the document: everything a file holds and a save writes, and nothing that plays.
//!
//! A song can hold an IT module, a SID-Wizard module, or both side by side. With them come the
//! loose SID instruments (S01 to S24, in hex), the patches of the two synths DUST and DUSK, the
//! mixer's settings, the chord table, and the rig: which SID chips and synths are switched on,
//! and which columns of the pattern they play.
//!
//! `open` takes a file's bytes. A project (.zon) names other files, and a `Resolver` from the
//! caller hands over theirs: nothing here opens a file. For saving, `saveSpec` gives
//! `project.serialize` what it needs.
//!
//! An `Engine` (graph.zig) keeps a pointer to its Song and reads through it while it plays, so a
//! Song is made on the heap and stays where it is. An export plays a `shadow`, a copy of the
//! settings over the same modules.

const std = @import("std");
const itf = @import("it/format.zig");
const itl = @import("it/loader.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const swexport = @import("sid/swexport.zig");
const sid_eng = @import("sid/engine.zig");
const sidrig = @import("sid/rig.zig");
const dustm = @import("sid/dust.zig");
const duskm = @import("sid/dusk.zig");
const dsp = @import("audio/dsp.zig");
const project = @import("project.zig");
const events = @import("events.zig");
const inplace = @import("inplace.zig");

// ---------------------------------------------------- the SID instruments

/// The loose SID instruments. All `CAP` slots are there from the start, the unused ones blank,
/// because a pattern names an instrument by its number. The keyboard and the SID columns read
/// them from the render thread while the program edits them.
pub const SwiPool = struct {
    /// 36, SID-Wizard's own limit. It does not depend on the number of chips: only an export to
    /// more than one chip has room for fewer, and refuses then.
    pub const CAP: usize = swexport.MAX_SW_INSTRUMENTS;

    insts: []swinst.SwInstrument = &.{},
    /// The file name each came with, only as a label. Allocated, one for each slot.
    names: [][]const u8 = &.{},

    /// `insts` into the first slots, the rest blank. Takes over the strings in `names`.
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

    /// The instruments a project file holds.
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

    /// How many slots the song uses: up to the last one that is not blank. (`insts.len` is
    /// always all of them.)
    pub fn count(self: *const SwiPool) usize {
        var n = self.insts.len;
        while (n > 0 and self.insts[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// The first blank slot, where a new instrument goes. Null when all are taken.
    pub fn firstBlank(self: *const SwiPool) ?usize {
        for (self.insts, 0..) |*i, k| {
            if (i.isBlank()) return k;
        }
        return null;
    }

    /// Puts an instrument into the first blank slot and returns its number, counted from 0.
    /// Takes over `name`.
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

    /// Puts an instrument into this slot, with a copy of `name`.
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

    /// Blanks a slot. The others keep their numbers.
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

// ---------------------------------------------------------------- the rig

/// A new song's: a few columns for samples, and one chip.
pub fn templateRig(model: sid_eng.Model) sidrig.Rig {
    var r = sidrig.Rig.init(); // every chip has its columns already
    r.it_channels = sidrig.DEFAULT_IT_CHANNELS;
    r.chips[0].model = @enumFromInt(@intFromEnum(model));
    return r;
}

/// One chip on any three columns: `--sid-channels 4,5,6`, and projects from before there were
/// more chips. `it_chans` is how many columns the module uses.
pub fn legacyRig(chans: [3]u8, count: usize, model: sid_eng.Model, it_chans: usize) sidrig.Rig {
    var r = sidrig.Rig.init();
    // with a chip the samples stay below the columns that chips have by default
    var limit = @min(it_chans, if (count > 0) sidrig.IT_CAP else sidrig.MAX_CHANNELS);
    if (count > 0) {
        // The columns of samples are the ones below the chip's first voice. The module's own
        // count would take in the SID columns as well.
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

/// `--sid-model`: every chip that is on gets this model. DUST's chips keep theirs.
pub fn forceChipModels(r: *sidrig.Rig, model: sid_eng.Model) void {
    for (&r.chips) |*c| {
        if (c.model != null) c.model = @enumFromInt(@intFromEnum(model));
    }
}

/// How many columns of samples a module needs: up to the last one with something in it, or the
/// default when the song is empty, and no more than the rig leaves free.
pub fn itColsOf(m: *const itf.Module, r: *const sidrig.Rig) u8 {
    const cap = r.itCap();
    // beside a SID-Wizard module the grid is narrower than 64: use all of it
    if (r.rigChanCount() == 0 and (m.contentChannels() orelse 0) > cap) return @intCast(cap);
    // Only below the cap: above it are the columns of the chips and synths, which keep their
    // notes in the same .it.
    const want: usize = if (m.contentChannelsBelow(cap)) |n|
        @max(n, itf.MIN_CHANNELS)
    else
        sidrig.DEFAULT_IT_CHANNELS;
    return @intCast(@max(@as(usize, 1), @min(want, cap)));
}

/// The same for a chip on any columns (`legacyRig`): the samples end where its voices begin.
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

/// The channel pans for the .it of a project: columns that hold no samples get the "disabled"
/// bit (128). Their notes are for a chip or a synth, and another tracker would play them with
/// samples. On a column of samples that bit is the song's own mute, and stays as it is.
pub fn sidPanMuted(m: *const itf.Module, r: *const sidrig.Rig) [itf.MAX_CHANNELS]u8 {
    const mask = marked(m, r);
    var out = m.chan_pan;
    for (&out, 0..) |*p, ch| {
        if (mask >> @intCast(ch) & 1 != 0) p.* |= 128;
    }
    return out;
}

/// The other way, for a project that was just opened: takes the bit from every column that may
/// have got it from a save, else our own player would keep the column mute. Before `Player.init`.
pub fn takeBackPanMute(m: *itf.Module, r: *const sidrig.Rig) void {
    const mask = marked(m, r);
    for (&m.chan_pan, 0..) |*p, ch| {
        if (mask >> @intCast(ch) & 1 != 0) p.* &= 0x7f;
    }
}

/// The columns that hold no samples, a bit each. With anything switched on, all from the place
/// where the samples end at the latest. And a column of something that is switched off, if there
/// are notes in it: so a plain song stays the file it is.
fn marked(m: *const itf.Module, r: *const sidrig.Rig) u64 {
    var mask = if (r.rigChanCount() == 0) 0 else r.drivenMask() | ~@as(u64, 0) << @intCast(r.itCap());
    const parked = r.silentMask() & ~mask;
    for (0..itf.MAX_CHANNELS) |ch| {
        const bit = @as(u64, 1) << @intCast(ch);
        if (parked & bit != 0 and m.channelHasCells(ch)) mask |= bit;
    }
    return mask;
}

/// For `--sid-channels` over an .it from a project: only those columns are known to be a chip's.
pub fn clearSidPanMute(mod: *itf.Module, chans: []const u8) void {
    for (chans) |ch| {
        if (ch < itf.MAX_CHANNELS) mod.chan_pan[ch] &= 0x7f;
    }
}

/// The model of the first chip that is on. Null = there is none.
pub fn firstLiveModel(r: *const sidrig.Rig) ?sid_eng.Model {
    for (r.chips) |c| {
        if (c.model) |m| return @enumFromInt(@intFromEnum(m));
    }
    return null;
}

// ---------------------------------------------------------------- opening

/// Which files are songs. An instrument (.swi) or a sample (.wav) goes into one.
pub const Kind = enum { it, swm, zon };

pub fn kindOf(name: []const u8) ?Kind {
    if (std.ascii.endsWithIgnoreCase(name, ".it")) return .it;
    if (swmod.isModuleName(name)) return .swm;
    if (std.ascii.endsWithIgnoreCase(name, ".zon")) return .zon;
    return null;
}

/// Hands over the files that a project names. `name` is as the project spells it, "song.it" or
/// "../x.swm", from the project's own folder. The bytes stay the caller's, and are read until
/// `open` returns. Null = there is no such file, and `open` fails with its name.
pub const Resolver = struct {
    ctx: *anyopaque,
    fetch: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
};

// --------------------------------------------------------------- the song

pub const Song = struct {
    gpa: std.mem.Allocator,

    module: ?*itf.Module = null,
    sw_module: ?*swmod.SwModule = null,
    /// The loose SID instruments, S01 to S24 (hex).
    swi_pool: SwiPool = .{},
    /// Which chips and synths are on, on which columns, how reSID samples, and how many columns
    /// hold samples. Changed through `setRig`, which keeps the next three in step.
    rig: sidrig.Rig = sidrig.Rig.init(),
    /// The first live chip's columns, for the places that only know one chip.
    sid_channels: [3]u8 = @splat(sidrig.UNBOUND),
    sid_chan_count: usize = 0,
    /// The model of a module's chip where nothing else names one, and of the keyboard's.
    sid_model: sid_eng.Model = .mos8580,
    /// Which of a SID-Wizard module's tunes an Engine plays, from its next `build` on.
    subtune: u8 = 0,
    /// The chords of the SID columns. A SID-Wizard module brings its own table, and then that one
    /// counts. `chords` is always a part of `chords_buf`: the render thread reads it while it is
    /// edited, so it may change its length but never its place.
    chords_buf: [swmod.CHORDS_CAP]u8 = @splat(0),
    chords: []u8 = &.{},
    chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    /// Who made the project.
    author_buf: [26]u8 = undefined,
    author_len: usize = 0,
    /// The `.comment` of the project file: kept and written back.
    comment: []const u8 = "",
    /// The settings of the last export.
    export_cfg: project.ExportCfg = .{},
    /// How many columns and patterns a jump goes in the pattern editor. What fits depends on the
    /// song, so it is saved with it.
    chan_hop: u8 = project.DEFAULT_CHAN_HOP,
    pat_hop: u8 = 4,
    /// Muted SID voices, bit chip * 3 + voice. The .it has no place for them: on a SID column its
    /// mute bit is there for other trackers (`sidPanMuted`).
    sid_mute: u16 = 0,
    /// The mixer's settings. The render thread takes them over when `room_gen` has changed: write
    /// here first, then count up.
    room: dsp.Room = .{},
    room_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// DUST's patches, D01 to D20 (hex). An unused one is the default patch. The render thread
    /// reads them here, never from a copy, so an edit is heard at once.
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    /// DUSK's patches, K01 to K20, the same way.
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),
    /// The song's markers, in no order. The render thread looks through them once a row, also
    /// while one is edited: the entry is written first, the count last, and at worst one marker
    /// comes with an old number once.
    markers: [events.MAX_MARKERS]events.Marker = undefined,
    n_markers: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    // ---- what only a project (.zon) has ----
    /// Was this opened from a project, or saved as one?
    zon: bool = false,
    /// The project's name. Owned.
    name: []const u8 = "",
    /// The song files as the project spells them, for the caller, who knows where they are. Owned.
    it_ref: ?[]const u8 = null,
    swm_ref: ?[]const u8 = null,
    /// Did the project say how many columns hold samples? If not, they are counted, and counted
    /// again when another module comes in.
    it_channels_declared: bool = false,
    /// The chips whose model the project named itself, a bit each. `takeSwmModels` leaves them.
    swm_named: u8 = 0,

    /// A `shadow`: the modules and instruments belong to the Song it was made from.
    shared: bool = false,

    /// An empty song: no module, blank instruments, default patches, a mixer that changes nothing.
    pub fn create(gpa: std.mem.Allocator) !*Song {
        const self = try gpa.create(Song);
        errdefer gpa.destroy(self);
        // in place (inplace.zig): a `Song` is more than 100 KB
        inplace.init(self, .{ .gpa = gpa });
        self.chords = self.chords_buf[0..0];
        self.swi_pool = try SwiPool.init(gpa, &.{}, &.{});
        return self;
    }

    /// Frees the song and everything in it. Not while an Engine plays it.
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

    /// A song from a file's bytes, which are the caller's again when this returns.
    ///
    /// Only a project needs the `resolver`, and only for a project does `diag` say in words why it
    /// was refused. What a user asks for beside the file (`--sid-model` and the like) is for the
    /// caller to set afterwards.
    ///
    /// This compiles the readers of all three kinds into your program. If you only need one,
    /// `openIt` and `openSwm` bring nothing else along.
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
                // from here on they are the Song's, and freed with it
                const m = module;
                module = null;
                const w = swm;
                swm = null;
                return fromProject(gpa, &p, m, w);
            },
        }
    }

    /// An .it: no chip, and as many columns as the song uses.
    pub fn openIt(gpa: std.mem.Allocator, bytes: []const u8) !*Song {
        const m = try itl.load(gpa, bytes);
        errdefer m.deinit();
        const self = try create(gpa);
        self.module = m;
        self.setRig(legacyRig(@splat(sidrig.UNBOUND), 0, .mos8580, m.usedChannels()));
        return self;
    }

    /// A SID-Wizard module (.swm, .sws, .swt or .swq), with as many chips as it is written for.
    pub fn openSwm(gpa: std.mem.Allocator, bytes: []const u8) !*Song {
        const sm = try swmod.load(gpa, bytes);
        errdefer sm.deinit();
        const self = try create(gpa);
        self.sw_module = sm;
        self.setRig(legacyRig(@splat(sidrig.UNBOUND), 0, .mos8580, 4));
        self.adoptSwmChips();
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

    /// A song from a parsed project and the modules it names. They are the Song's from here on,
    /// also when this fails.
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
        self.swi_pool.deinit(gpa);
        self.swi_pool = .{};
        self.swi_pool = try SwiPool.fromBank(gpa, p.swi_bank);
        self.room = p.room;
        self.sid_mute = p.sid_mute;
        self.export_cfg = p.bounce;
        @memcpy(self.chords_buf[0..p.chords_len], p.chords[0..p.chords_len]);
        self.chords = self.chords_buf[0..p.chords_len];
        swmod.computeChordBases(self.chords, &self.chord_bases);
        self.adoptDustBank(p.dust_bank);
        self.adoptDuskBank(p.dusk_bank);
        self.adoptMarkers(p.markers);
        self.setRig(p.rig);
        if (!p.it_channels_declared) self.adoptItChannels();
        // the chips the project describes keep their model and pan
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
        self.sid_model = firstLiveModel(&self.rig) orelse .mos8580;
        if (self.module) |m| takeBackPanMute(m, &self.rig);
        return self;
    }

    /// A copy for an export. The modules are shared, everything else is copied, so that an edit
    /// during the export changes nothing in it. `bare` leaves the mixer and the saved SID mutes
    /// out: the song files alone. The original has to live longer.
    pub fn shadow(gpa: std.mem.Allocator, src: *const Song, bare: bool) !*Song {
        const self = try gpa.create(Song);
        // in place as in `create`, the big parts straight across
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
        // the chords point into this copy's own buffer
        self.chords = self.chords_buf[0..src.chords.len];
        swmod.computeChordBases(self.chords, &self.chord_bases);
        self.adoptMarkers(src.markerSlice());
        return self;
    }

    // ---- the markers ----

    pub fn markerSlice(self: *const Song) []const events.Marker {
        return self.markers[0..self.n_markers.load(.acquire)];
    }

    fn markerIndex(self: *const Song, pattern: u8, row: u16, chan: u8) ?usize {
        for (self.markerSlice(), 0..) |m, i| {
            if (m.pattern == pattern and m.row == row and m.chan == chan) return i;
        }
        return null;
    }

    /// The number of the marker at this place, if there is one.
    pub fn markerAt(self: *const Song, pattern: u8, row: u16, chan: u8) ?u16 {
        const i = self.markerIndex(pattern, row, chan) orelse return null;
        return self.markers[i].value;
    }

    /// Sets a marker, or gives the one at this place a new number. False = the table is full.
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

    /// Removes the marker at a place. False = there was none.
    pub fn clearMarker(self: *Song, pattern: u8, row: u16, chan: u8) bool {
        const i = self.markerIndex(pattern, row, chan) orelse return false;
        const n = self.n_markers.load(.acquire);
        if (i + 1 < n) self.markers[i] = self.markers[n - 1];
        self.n_markers.store(n - 1, .release);
        return true;
    }

    /// Replaces them all. What is too much is left out.
    pub fn adoptMarkers(self: *Song, table: []const events.Marker) void {
        const n: u16 = @intCast(@min(table.len, events.MAX_MARKERS));
        @memcpy(self.markers[0..n], table[0..n]);
        self.n_markers.store(n, .release);
    }

    // ---- the rig ----

    /// The only way to change the rig: what is derived from it follows.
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
            break; // the first live chip is all this view holds
        }
        if (r.chips[0].model) |m| self.sid_model = @enumFromInt(@intFromEnum(m));
    }

    /// Switches everything off. The notes stay in their columns.
    pub fn clearRig(self: *Song) void {
        var r = sidrig.Rig.init(); // with no chip the samples may have all columns
        r.it_channels = if (self.module) |m|
            itColsOf(m, &r)
        else
            sidrig.DEFAULT_IT_CHANNELS;
        self.setRig(r);
    }

    /// Counts the columns of samples again, for a module that has just come in. The chips and
    /// synths stay as they are.
    pub fn adoptItChannels(self: *Song) void {
        const m = self.module orelse return;
        var r = self.rig;
        r.setItChannels(measuredItChannels(&r, m)) catch return;
        self.setRig(r);
    }

    /// Gives the rig the chips a SID-Wizard module is written for. They have a model and a pan,
    /// which the module itself cannot say, and no columns: their notes are in the module's own
    /// tracks. A chip that has a model already keeps it; chips the module does not use go off.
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

    /// Models for the module's chips, one each, from a file beside the module that the caller
    /// read. Chips whose model the project named keep it. Returns the chips that took one, a bit each.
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

    // ---- the modules ----

    /// Replaces the IT module and frees the old one. The rig is the caller's to adjust.
    pub fn setModule(self: *Song, m: ?*itf.Module) void {
        if (self.module) |old| old.deinit();
        self.module = m;
    }

    /// The same for the SID-Wizard module.
    pub fn setSwm(self: *Song, sm: ?*swmod.SwModule) void {
        if (self.sw_module) |old| old.deinit();
        self.sw_module = sm;
    }

    /// All SID instruments blank again.
    pub fn freshPool(self: *Song) void {
        self.swi_pool.deinit(self.gpa);
        self.swi_pool = SwiPool.init(self.gpa, &.{}, &.{}) catch .{};
    }

    /// Takes over a project's DUST patches, by value. Those it does not have are the default.
    pub fn adoptDustBank(self: *Song, bank: []const dustm.Patch) void {
        inplace.set(&self.dust_bank, @splat(dustm.defaultPatch()));
        for (bank, 0..) |p, i| {
            if (i >= dustm.PATCHES) break;
            self.dust_bank[i] = p;
        }
    }

    /// The same for DUSK.
    pub fn adoptDuskBank(self: *Song, bank: []const duskm.Patch) void {
        inplace.set(&self.dusk_bank, @splat(duskm.defaultPatch()));
        for (bank, 0..) |p, i| {
            if (i >= duskm.PATCHES) break;
            self.dusk_bank[i] = p;
        }
    }

    // ---- names ----

    /// An empty one has to be the literal "": `std.zon` leaves a field out when it is the very
    /// slice of its default, not when it is equal to it.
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

    /// After a save as a project: its name, and its song files as they are spelled in it.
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

    /// What this song puts into its project file. The caller adds the name, the spelling of the
    /// song files, `declare_it_channels` and the comment at the top. `swi_bank` holds the SID
    /// instruments as files.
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
            .dust_bank = &self.dust_bank,
            .dusk_bank = &self.dusk_bank,
            .markers = self.markerSlice(),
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

test "a save mutes the columns that hold no samples, and no other" {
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

    // a module's chips have no columns: 64 of samples
    r = sidrig.Rig.init().adoptFileChips(2, .mos8580);
    try t.expectEqual(0, muted(m, &r));
    r.dust[0].on = true;
    try t.expectEqual(from(49), muted(m, &r));

    // a column of something that is off is muted when it holds a note; not an empty one, not one
    // that the grid shows, and none below CH41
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
    r.dust[0].on = true; // and DUSK's second column is off
    try t.expectEqual(bit(42) | from(49), muted(m, &r));
    r = sidrig.Rig.init().adoptFileChips(1, .mos8580); // the chips off, a module beside it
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

test "a project's marks go there and back, twice, with every slot and chip on and off" {
    const gpa = t.allocator;
    const itw = @import("it/writer.zig");
    // each state is what is on: chips, DUST, DUSK
    const states = [_]struct { u4, u4, u8 }{
        .{ 0, 0, 0 },    .{ 1, 0, 0 }, .{ 0b1010, 0, 0 }, .{ 0, 2, 0 },
        .{ 0, 0, 0x80 }, .{ 1, 1, 1 }, .{ 0, 5, 0x22 },
        .{ 0, 1, 0 }, // DUST on, DUSK off
    };
    for (states) |on| {
        const m = try itf.Module.createSeeded(gpa, "marks");
        // a note in every column, whether something plays it or not
        for (0..itf.MAX_CHANNELS) |ch| m.patterns[0].cells[ch] = .{ .note = 61, .ins = 1 };
        m.chan_pan[4] |= 128; // a mute of the song's own, on CH05
        m.chan_pan[9] = 100; // surround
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
            // as the program saves it (main.zig, `projectIt`)
            var w = doc.module.?.*;
            w.chan_pan = sidPanMuted(doc.module.?, &doc.rig);
            const it = try itw.write(gpa, &w);
            if (last) |b| {
                defer gpa.free(b);
                try t.expectEqualSlices(u8, b, it); // the second save writes nothing new
            }
            last = it;
            // the file is the module's, but for the top bit of the pans at $40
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
            // the song's own mute and nothing else, also where nothing plays
            try t.expectEqualSlices(u8, &pans, &doc.module.?.chan_pan);
            try t.expectEqual(live.rig.it_channels, doc.rig.it_channels);
            // what is off is marked, whatever else is on
            try t.expectEqual(doc.rig.notSamples() | 1 << 4, mutedIn(sidPanMuted(doc.module.?, &doc.rig)));
        }
    }
}

/// The columns that DUET 0.11.0 and 0.12.0 marked: fewer than today.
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

test "a file with the marks of 0.11.0 or 0.12.0 opens with every one of them taken back" {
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

test "a co-play's width - a song that goes past CH52 fills the grid, a parked SID's notes do not widen it" {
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
    // the chips switched off, then the module: the width is not what the notes say, so a save
    // has to spell it out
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

test "the Song built in place is its own default literal, field by field — and so is its shadow" {
    // Garbage under the reference, so that a field `create` forgets cannot match by luck. The two
    // fields it derives (the instruments, the chords) are handed across and checked on their own.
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

    // refilled, a bank is the default again
    a.dust_bank[3].amp = 1;
    a.dusk_bank[30].sample = 7;
    a.adoptDustBank(&.{});
    a.adoptDuskBank(&.{});
    try inplace.expectSame(Song, a, b);

    // The shadow. Every field it copies gets a value no default has, or a forgotten one would
    // read as the default and pass.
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
        /// the shadow as a plain literal, and what it derives after it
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
            r.chords = sh_.chords; // a part of the shadow's own buffer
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

/// Are two IT modules the same? By the writer's bytes, and by three facts of the header that it
/// does not write: the two version stamps, and how many patterns the file declared.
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

/// Are two SID-Wizard modules the same? By the writer's bytes.
fn expectSameSwm(gpa: std.mem.Allocator, got: *const swmod.SwModule, want: *const swmod.SwModule) !void {
    const sww = @import("sid/swwriter.zig");
    const g = try sww.write(gpa, got);
    defer gpa.free(g);
    const w = try sww.write(gpa, want);
    defer gpa.free(w);
    try t.expectEqualSlices(u8, w, g);
}

/// Is everything in `got` as in a new song, but for the five fields that opening a module sets
/// (the two modules, the rig, `sid_channels` and `sid_chan_count`)? Those are the caller's to
/// check. It does not call `open`, so a field too many is seen.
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

test "openIt is the plain IT session and nothing else — the loader's module, no chip, the song's own width" {
    const gpa = t.allocator;
    // ten columns, an empty song, and one that uses all of them
    for ([_]struct { cell_chan: ?usize, width: u8 }{
        .{ .cell_chan = 9, .width = 10 }, // row 0, channel 10
        .{ .cell_chan = null, .width = 4 }, // nothing typed in
        .{ .cell_chan = 63, .width = 64 },
    }) |case| {
        const src = try itf.Module.createSeeded(gpa, "b3-it");
        if (case.cell_chan) |ch| src.patterns[0].cells[ch] = .{ .note = 60, .ins = 1 };
        const bytes = try @import("it/writer.zig").write(gpa, src);
        src.deinit();
        defer gpa.free(bytes);
        const s = try Song.openIt(gpa, bytes);
        defer s.destroy();
        // the loader's module, and no other
        const ref = try itl.load(gpa, bytes);
        defer ref.deinit();
        try expectSameModule(gpa, s.module.?, ref);
        try t.expect(s.sw_module == null);
        // no chip, and as many columns as the song uses
        try t.expectEqual(@as(usize, case.width), ref.usedChannels());
        var rig = sidrig.Rig.init();
        rig.it_channels = case.width;
        try inplace.expectSame(sidrig.Rig, &s.rig, &rig);
        try t.expectEqual(case.width, s.rig.it_channels);
        try t.expectEqual(@as(usize, 0), s.rig.activeCount());
        try t.expectEqual(@as(usize, 0), s.sid_chan_count);
        try t.expectEqualSlices(u8, &@as([3]u8, @splat(sidrig.UNBOUND)), &s.sid_channels);
        // no project: the default model, no chords, blank instruments
        try t.expectEqual(sid_eng.Model.mos8580, s.sid_model);
        try t.expect(!s.zon);
        try t.expectEqual(@as(usize, 0), s.chords.len);
        try t.expectEqual(SwiPool.CAP, s.swi_pool.insts.len);
        try t.expectEqual(@as(usize, 0), s.swi_pool.count());
        try expectFreshElsewhere(gpa, s);
    }
}

test "openSwm is the plain SID-Wizard session and nothing else — the loader's module, the module's own chips" {
    const gpa = t.allocator;
    const sm = try swmod.createTemplate(gpa, 2); // a .sws: two chips
    const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
    sm.deinit(); // frees the module and itself
    defer gpa.free(bytes);
    const s = try Song.openSwm(gpa, bytes);
    defer s.destroy();
    const ref = try swmod.load(gpa, bytes);
    defer ref.deinit();
    try expectSameSwm(gpa, s.sw_module.?, ref);
    try t.expect(s.module == null);
    // two chips, both the default model, on no column; four columns of samples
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

/// Are two songs, opened from the same bytes, the same document? Each has its own modules and
/// instruments, so those are compared by value, and the rest by its bits.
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

test "open's .it/.swm arms add nothing to the road — open(.it) IS openIt, open(.swm) IS openSwm" {
    // What `openIt` and `openSwm` build is checked above. This one fails when `open` does more
    // than call them.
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
        // refused the same way, and nothing is left allocated
        try t.expectError(error.NotAnItFile, Song.openIt(gpa, bytes[1..]));
        try t.expectError(error.NotAnItFile, Song.open(gpa, bytes[1..], .it, null, null));
    }
    {
        const sm = try swmod.createTemplate(gpa, 2);
        const bytes = try @import("sid/swwriter.zig").write(gpa, sm);
        sm.deinit(); // frees the module and itself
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

/// Opens a song and closes it, for the walk below.
fn openAndClose(gpa: std.mem.Allocator, bytes: []const u8, road: enum { open_it, it, open_swm, swm }) !void {
    const s = switch (road) {
        .open_it => try Song.open(gpa, bytes, .it, null, null),
        .it => try Song.openIt(gpa, bytes),
        .open_swm => try Song.open(gpa, bytes, .swm, null, null),
        .swm => try Song.openSwm(gpa, bytes),
    };
    s.destroy();
}

test "every road gives back all it took when an allocation fails — the loader's module included" {
    // fails each allocation in turn, and counts what is left
    const gpa = t.allocator;
    const m = try itf.Module.createSeeded(gpa, "b3-oom");
    const it_bytes = try @import("it/writer.zig").write(gpa, m);
    m.deinit();
    defer gpa.free(it_bytes);
    const sm = try swmod.createTemplate(gpa, 2);
    const swm_bytes = try @import("sid/swwriter.zig").write(gpa, sm);
    sm.deinit(); // frees the module and itself
    defer gpa.free(swm_bytes);
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ it_bytes, .it });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ it_bytes, .open_it });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ swm_bytes, .swm });
    try t.checkAllAllocationFailures(gpa, openAndClose, .{ swm_bytes, .open_swm });
}

/// A resolver over a table of two files.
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
    // the bit that a save sets on the SID's columns is gone
    try t.expect(s.module.?.chan_pan[5] & 0x80 == 0);
    try t.expectEqual(@as(usize, 0), diag.note().len);

    // a file the caller does not have: refused, and the reason names it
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
    try t.expect(sh.chords.ptr == &sh.chords_buf); // its own buffer
    try t.expectEqualSlices(u8, src.chords, sh.chords);
    try t.expectEqual(@as(usize, 1), sh.rig.activeCount());
    // the original may change, the shadow does not
    src.room.master.fader.db = 0;
    try t.expectEqual(@as(f32, -6), sh.room.master.fader.db);

    const bare = try Song.shadow(gpa, src, true);
    defer bare.destroy();
    try t.expectEqual(@as(u16, 0), bare.sid_mute);
    try t.expectEqual(@as(f32, 0), bare.room.master.fader.db);
    try t.expect(bare.chords.len == 2); // the chords are the song's, not the mixer's
}

test "a file beside the module fills the chips no .zon named, and only those" {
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

test "a project around a lone module holds everything the song has, there and back" {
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
