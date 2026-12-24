//! AN INSTRUMENT, COPIED (XXXII, m64's s175c; XXXIV.3) — ALT+C / ALT+P on
//! the instruments page, the pure half: what a copy HOLDS and what a paste
//! WILL DO, decided before anything moves (THE IMPORT's shape —
//! insimport.zig). main.zig's `insCopy` / `insPaste` are the roads.
//!
//! ONE CLIPBOARD since s182: the last thing copied in any DUET, a pattern
//! block or an instrument, is what ALT+P pastes. `clipitem.zig` turns a
//! `Clip` into a file's bytes and back, `clipfile.zig` keeps the files. A
//! `Clip` is the copy on its way in or out.
//!
//! THE CLIP OWNS ITS COPY. It outlives every document in the session, so
//! nothing in it may point into a Song: a Song's arena dies at the next
//! content swap, and a pointer that outlives it is the s175 segfault's class
//! (GOTCHAS § Our own architecture, *a mirror re-pointed once a frame*).
//! Every slice a copy holds — a name, a filename, PCM, a label, a chord — is
//! re-duped into the clip's own arena, which the next copy resets and the
//! session's end frees.
//!
//! SAME FAMILY ONLY (m64): a P## onto a P##, an I## onto an I##, a D##
//! onto a D##, a K## onto a K##. S## and W## are ONE family — both are a
//! SID-Wizard instrument, the same bytes; which of the two lists a
//! session has is the file mode's business.
//!
//! THE SAMPLES TRAVEL (m64, s176). An I##'s note map names P## NUMBERS
//! and a K##'s SAMPLE names one P## as its wavetable; pasted into
//! another song, a number alone would play whatever that song keeps in
//! the slot. So the copy carries every sample it plays, and the paste
//! lands each one the way THE PATCH IMPORT lands a wavetable (SETTLED,
//! M41's laws 1–2): an identical sample already there is REUSED
//! (content equality, the name excluded — `insimport.sampleEqlContent`),
//! the SAME number first, so a paste inside one song moves no sample and
//! rewrites no map; otherwise it fills the first blank P##, and with no
//! blank left the whole paste REFUSES — an instrument landed on the
//! wrong samples is not the one that was copied.
//!
//! THE CHORD TRAVELS TOO (m64, s182). A SID-Wizard instrument's only
//! outside reference is the chord its arp table calls. The copy takes that
//! chord along, and the paste lands it by IMPORT ALL's rule (`planChord`):
//! an identical one already in this song is used, the SAME number first;
//! otherwise it takes the lowest free number. With the chord table full the
//! instrument lands without it, and the receipt says the chord stayed behind.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const dustm = duet.sid.dust;
const duskm = duet.sid.dusk;
const insimport = @import("insimport.zig");
const chordedit = @import("chordedit.zig");
const insclip = @This();

/// The five lists a copy can come from and go to.
pub const Family = enum {
    sample,
    instrument,
    sw,
    dust,
    dusk,

    /// The list, as every receipt names it.
    pub fn list(self: Family) []const u8 {
        return switch (self) {
            .sample => "P##",
            .instrument => "I##",
            .sw => "S## or W##",
            .dust => "D##",
            .dusk => "K##",
        };
    }
};

/// A sample the copy carries — one an I##'s map names, or a K##'s
/// wavetable — with the 1-based number it had where it was copied.
pub const Carried = struct { num: u8, smp: itf.Sample };

/// The chord an S## / W## arps, as it was where it was copied.
pub const Chord = struct {
    num: u8,
    exists: bool,
    entries: []const u8,
    term: u8,
};

pub const Sw = struct {
    inst: swinst.SwInstrument,
    /// The S## pool's ORIGIN LABEL (XVII: the `.swi` it was read out of
    /// once); a W## has none.
    label: []const u8 = "",
    chord: ?Chord = null,

    /// It calls a chord, and that chord had notes where it was copied.
    pub fn bringsChord(self: *const Sw) bool {
        return insclip.bringsChord(self.chord);
    }
};

/// Is there anything to bring? An empty chord is not worth a number.
pub fn bringsChord(chord: ?Chord) bool {
    const c = chord orelse return false;
    return c.exists and c.entries.len > 0 and c.entries.len < swmod.CHORDS_CAP;
}

pub const Held = union(Family) {
    sample: itf.Sample,
    instrument: itf.Instrument,
    sw: Sw,
    dust: dustm.Patch,
    dusk: duskm.Patch,
};

pub const CopyError = error{
    /// The slot is empty — there is no instrument to copy (a patch slot
    /// is never empty: its blank IS the default patch, a real sound).
    Empty,
    /// A K## whose SAMPLE names an empty P##: its wavetable cannot
    /// travel, and M41 never lands a K## silently on another table.
    NoWavetable,
} || std.mem.Allocator.Error;

pub const Clip = struct {
    arena: std.heap.ArenaAllocator,
    held: ?Held = null,
    /// The samples the held I## / K## plays (empty for the other three).
    carried: []const Carried = &.{},

    pub fn init(gpa: std.mem.Allocator) Clip {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Clip) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn family(self: *const Clip) ?Family {
        return if (self.held) |h| std.meta.activeTag(h) else null;
    }

    /// The held object's own name, as its list shows it.
    pub fn name(self: *const Clip) []const u8 {
        const h = &(self.held orelse return "");
        return switch (h.*) {
            .sample => |*s| s.name,
            .instrument => |*i| i.name,
            .sw => |*s| s.inst.nameTrim(),
            .dust => |*p| p.nameTrim(),
            .dusk => |*p| p.nameTrim(),
        };
    }

    /// Empty the clip and hand out its arena for the next copy. Every
    /// refusal is decided BEFORE this runs, so a refused copy keeps what
    /// the clipboard held.
    fn begin(self: *Clip) std.mem.Allocator {
        self.drop();
        return self.arena.allocator();
    }

    fn drop(self: *Clip) void {
        _ = self.arena.reset(.free_all);
        self.held = null;
        self.carried = &.{};
    }

    pub fn copySample(self: *Clip, src: *const itf.Sample) CopyError!void {
        if (src.isBlank()) return error.Empty;
        const a = self.begin();
        errdefer self.drop();
        self.held = .{ .sample = try dupeSample(a, src) };
    }

    /// An I##, and every sample its map plays: each number the map names
    /// once, in number order. A number naming an EMPTY slot is not
    /// carried — the keys on it played nothing, and the paste lands them
    /// on nothing (`landInstrument`).
    pub fn copyInstrument(
        self: *Clip,
        src: *const itf.Instrument,
        samples: []const itf.Sample,
    ) CopyError!void {
        if (src.isBlank()) return error.Empty;
        const a = self.begin();
        errdefer self.drop();
        var ins = src.*;
        ins.name = try a.dupe(u8, src.name);
        ins.filename = try a.dupe(u8, src.filename);
        var named = std.StaticBitSet(256).initEmpty();
        for (src.note_map) |e| {
            if (e.sample != 0) named.set(e.sample);
        }
        var list: std.ArrayList(Carried) = .{};
        var it = named.iterator(.{});
        while (it.next()) |n| {
            const i = n - 1;
            if (i >= samples.len or samples[i].isBlank()) continue;
            try list.append(a, .{ .num = @intCast(n), .smp = try dupeSample(a, &samples[i]) });
        }
        self.carried = list.items;
        self.held = .{ .instrument = ins };
    }

    /// An S## / W##, its origin label, and the chord its arp table
    /// calls, read out of the table it plays in.
    pub fn copySw(
        self: *Clip,
        src: *const swinst.SwInstrument,
        label: []const u8,
        chords: []const u8,
    ) CopyError!void {
        if (src.isBlank()) return error.Empty;
        const a = self.begin();
        errdefer self.drop();
        self.held = .{ .sw = .{
            .inst = src.*,
            .label = try a.dupe(u8, label),
            .chord = try chordOf(a, src, chords),
        } };
    }

    /// A D## references nothing — verbatim, the ENGINE byte included
    /// (a patch this build cannot play travels as it is).
    pub fn copyDust(self: *Clip, src: *const dustm.Patch) void {
        _ = self.begin();
        self.held = .{ .dust = src.* };
    }

    /// A K## and its wavetable. `$00` is the built-in table and needs
    /// nothing; a patch on another engine is left as it is (its SAMPLE
    /// byte means what that engine says, not ours).
    pub fn copyDusk(
        self: *Clip,
        src: *const duskm.Patch,
        samples: []const itf.Sample,
    ) CopyError!void {
        const reads = src.engine == duskm.ENGINE_DUSK_V1 and src.sample != 0;
        if (reads) {
            const i: usize = src.sample - 1;
            // the rack's own test for a table it can scan (buildSets)
            if (i >= samples.len or samples[i].data.len == 0 or samples[i].length == 0)
                return error.NoWavetable;
        }
        const a = self.begin();
        errdefer self.drop();
        if (reads) {
            const one = try a.alloc(Carried, 1);
            one[0] = .{ .num = src.sample, .smp = try dupeSample(a, &samples[src.sample - 1]) };
            self.carried = one;
        }
        self.held = .{ .dusk = src.* };
    }
};

/// The chord an instrument's WF/ARP table calls, out of the chord table it
/// plays in and into `a`; null = it calls none.
pub fn chordOf(a: std.mem.Allocator, src: *const swinst.SwInstrument, chords: []const u8) std.mem.Allocator.Error!?Chord {
    const num = insimport.chordOf(src) orelse return null;
    const v = chordedit.view(chords, num);
    return .{ .num = num, .exists = v.exists, .entries = try a.dupe(u8, v.entries), .term = v.term };
}

/// The whole struct, and everything it points at in `a` (s46: a sample
/// copy is the whole struct or it is a bug).
fn dupeSample(a: std.mem.Allocator, src: *const itf.Sample) !itf.Sample {
    var s = src.*;
    s.name = try a.dupe(u8, src.name);
    s.filename = try a.dupe(u8, src.filename);
    s.data = try a.dupe(i16, src.data);
    return s;
}

// ------------------------------------------------------------ the plan

/// An I##'s 120 keys can name at most 120 different samples.
pub const MAX_CARRIED = 120;

/// Where one carried sample will play in the target song.
pub const Landing = struct {
    /// 1-based P## it plays from; 0 = nowhere left to put it.
    num: u8 = 0,
    /// It FILLS a blank slot (the paste writes it), rather than finding
    /// an identical sample already there.
    fresh: bool = false,
};

pub const SamplePlan = struct {
    /// Parallel to the clip's `carried`.
    land: [MAX_CARRIED]Landing = @splat(.{}),
    n: usize = 0,
    /// Blank slots it fills.
    fresh: usize = 0,
    /// Samples with no blank slot left — any at all refuses the paste.
    short: usize = 0,
};

/// THE ONE DECISION, before anything moves: for each carried sample, an
/// identical one already in the target — its own number first, then the
/// lowest — or a twin this same paste brings, or the next blank slot.
pub fn planSamples(carried: []const Carried, target: []const itf.Sample) SamplePlan {
    var p = SamplePlan{ .n = @min(carried.len, MAX_CARRIED) };
    var next: usize = 0;
    for (carried[0..p.n], 0..) |*c, i| {
        if (findHome(target, c)) |n| {
            p.land[i] = .{ .num = n };
            continue;
        }
        // two keys' samples with the same content land once
        var twin: ?u8 = null;
        for (carried[0..i], p.land[0..i]) |*pc, pl| {
            if (pl.fresh and insimport.sampleEqlContent(&pc.smp, &c.smp)) {
                twin = pl.num;
                break;
            }
        }
        if (twin) |n| {
            p.land[i] = .{ .num = n };
            continue;
        }
        while (next < target.len and !target[next].isBlank()) next += 1;
        if (next >= target.len) {
            p.short += 1;
            continue;
        }
        p.land[i] = .{ .num = @intCast(next + 1), .fresh = true };
        p.fresh += 1;
        next += 1;
    }
    return p;
}

fn findHome(target: []const itf.Sample, c: *const Carried) ?u8 {
    // a BLANK slot is never a home: a name-only sample compares equal
    // to one on content alone, and would land its keys on nothing
    const own: usize = @as(usize, c.num) - 1;
    if (own < target.len and !target[own].isBlank() and
        insimport.sampleEqlContent(&target[own], &c.smp)) return c.num;
    for (target, 0..) |*s, i| {
        if (!s.isBlank() and insimport.sampleEqlContent(s, &c.smp)) return @intCast(i + 1);
    }
    return null;
}

/// The I## as it will land: each map entry names where its sample
/// landed; an entry whose sample was not carried (an empty slot where it
/// was copied) names nothing, which is what it played there.
pub fn landInstrument(src: *const itf.Instrument, carried: []const Carried, p: *const SamplePlan) itf.Instrument {
    var out = src.*;
    for (&out.note_map) |*e| {
        if (e.sample == 0) continue;
        e.sample = for (carried[0..p.n], p.land[0..p.n]) |c, l| {
            if (c.num == e.sample) break l.num;
        } else 0;
    }
    return out;
}

/// The K## as it will land: SAMPLE names where its wavetable landed.
pub fn landDusk(src: *const duskm.Patch, p: *const SamplePlan) duskm.Patch {
    var out = src.*;
    if (p.n == 1) out.sample = p.land[0].num;
    return out;
}

/// Where the copied instrument's chord will play in the target song:
/// IMPORT ALL's decision (`insimport.plan`) over the ONE chord the copy
/// brought, with the samples' own-number-first rule in front of it — a paste
/// inside one song must not move an instrument to a twin of its chord.
/// `out` receives the rebuilt chord table when the plan grows it.
pub fn planChord(sw: *const Sw, chords: []const u8, out: *[swmod.CHORDS_CAP]u8) insimport.Plan {
    const as_it_is = insimport.Plan{ .inst = sw.inst };
    if (!sw.bringsChord()) return as_it_is;
    const c = sw.chord.?;
    const v = chordedit.view(chords, c.num);
    if (v.exists and v.term == c.term and std.mem.eql(u8, v.entries, c.entries)) return as_it_is;
    // a table of one: the plan reads the chord out of it as number 1
    var one = sw.inst;
    one.data[swinst.OFF_DEF_CHORD] = 1;
    var src: [swmod.CHORDS_CAP]u8 = undefined;
    @memcpy(src[0..c.entries.len], c.entries);
    src[c.entries.len] = c.term;
    var p = insimport.plan(&one, src[0 .. c.entries.len + 1], chords, true, out);
    if (p.full != null) p.inst = sw.inst; // it lands as it was
    return p;
}

// -------------------------------------------------- nothing to paste

/// A verb that changed nothing owes no record (GOTCHAS § Undo): the
/// target already holds exactly what the paste would land.
pub fn sameSample(a: *const itf.Sample, b: *const itf.Sample) bool {
    return insimport.sampleEqlContent(a, b) and
        std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.filename, b.filename);
}

pub fn sameInstrument(a: *const itf.Instrument, b: *const itf.Instrument) bool {
    var x = a.*;
    var y = b.*;
    x.name = "";
    x.filename = "";
    y.name = "";
    y.filename = "";
    return std.meta.eql(x, y) and
        std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.filename, b.filename);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn pcmSample(name: []const u8, pcm: []i16, rate: u32) itf.Sample {
    return .{
        .name = name,
        .length = @intCast(pcm.len),
        .c5speed = rate,
        .flags = .{ .has_data = true, .bits16 = true },
        .data = pcm,
    };
}

test "XXXII: the clipboard OWNS its copy — the source can die under it" {
    // the s175 class: a Song's arena dies at ^O, and a clip holding a
    // pointer into it would read freed memory at the paste. The source
    // module here is freed between the copy and the read.
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    {
        const src = try itf.Module.createEmpty(t.allocator, "a");
        defer src.deinit();
        const pcm = [_]i16{ 1, -2, 3, -4, 5 };
        _ = try src.appendSample("kick", "kick.wav", 22050, 1, &pcm);
        try clip.copySample(&src.samples[0]);
    }
    try t.expectEqual(Family.sample, clip.family().?);
    const s = &clip.held.?.sample;
    try t.expectEqualStrings("kick", s.name);
    try t.expectEqualStrings("kick.wav", s.filename);
    try t.expectEqualSlices(i16, &.{ 1, -2, 3, -4, 5 }, s.data);
    try t.expectEqual(@as(u32, 22050), s.c5speed);
}

test "XXXII: a P## round trip lands the whole struct in the target's arena" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const b = try itf.Module.createEmpty(t.allocator, "b");
    defer b.deinit();
    const pcm = [_]i16{ 9, 8, 7, 6, 5, 4 };
    _ = try a.appendSample("pad", "pad.wav", 44100, 1, &pcm);
    a.samples[0].flags.loop = true;
    a.samples[0].loop_begin = 2;
    a.samples[0].loop_end = 6;
    a.samples[0].vib_depth = 12;
    _ = try b.appendSample("old", "old.wav", 8000, 1, &pcm);
    try clip.copySample(&a.samples[0]);
    // ALT+P onto P01 of the other song: the slot under the cursor
    _ = try b.importSampleAt(0, &clip.held.?.sample);
    try t.expect(sameSample(&a.samples[0], &b.samples[0]));
    // ... and the PCM is the TARGET's own, not the clip's
    try t.expect(b.samples[0].data.ptr != clip.held.?.sample.data.ptr);
    clip.drop();
    try t.expectEqualSlices(i16, &pcm, b.samples[0].data);
}

test "XXXII: an empty slot copies nothing, and a refused copy keeps the clip" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const blank = itf.Sample{};
    try t.expectError(error.Empty, clip.copySample(&blank));
    try t.expectEqual(@as(?Family, null), clip.family());
    clip.copyDust(&dustm.defaultPatch()); // a patch slot is never empty
    try t.expectEqual(Family.dust, clip.family().?);
    const bi = itf.blankInstrument();
    try t.expectError(error.Empty, clip.copyInstrument(&bi, &.{}));
    try t.expectEqual(Family.dust, clip.family().?); // still the D##
    const bsw = swinst.blankInstrument();
    try t.expectError(error.Empty, clip.copySw(&bsw, "", &.{}));
    try t.expectEqual(Family.dust, clip.family().?);
}

test "XXXII: an I## carries every sample its map names, once, in number order" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const p1 = [_]i16{ 1, 1, 1, 1 };
    const p2 = [_]i16{ 2, 2, 2, 2 };
    _ = try a.appendSample("one", "", 8363, 1, &p1);
    _ = try a.appendSample("two", "", 8363, 1, &p2);
    var ins = itf.blankInstrument();
    ins.name = "keys";
    for (&ins.note_map, 0..) |*e, n| e.sample = if (n < 60) 2 else 1;
    ins.note_map[100].sample = 7; // an EMPTY slot where it was copied
    try clip.copyInstrument(&ins, a.samples);
    try t.expectEqual(@as(usize, 2), clip.carried.len);
    try t.expectEqual(@as(u8, 1), clip.carried[0].num);
    try t.expectEqual(@as(u8, 2), clip.carried[1].num);
    try t.expectEqualSlices(i16, &p2, clip.carried[1].smp.data);
    try t.expect(clip.carried[1].smp.data.ptr != a.samples[1].data.ptr);
}

test "XXXII: inside ONE song the samples are found where they are — the map unmoved" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const p1 = [_]i16{ 5, 5, 5, 5 };
    // P01 and P03 hold the SAME content: the map names P03, and the own
    // number wins over the lowest, so the map is not rewritten to P01
    _ = try a.appendSample("x", "", 8363, 1, &p1);
    _ = try a.appendSample("y", "", 8000, 1, &p1);
    _ = try a.appendSample("x2", "", 8363, 1, &p1);
    var ins = itf.blankInstrument();
    ins.name = "lead";
    ins.note_map[60].sample = 3;
    ins.note_map[61].sample = 2;
    try clip.copyInstrument(&ins, a.samples);
    const p = planSamples(clip.carried, a.samples);
    try t.expectEqual(@as(usize, 0), p.fresh);
    try t.expectEqual(@as(usize, 0), p.short);
    const landed = landInstrument(&clip.held.?.instrument, clip.carried, &p);
    try t.expect(sameInstrument(&landed, &ins));
}

test "XXXII: across songs the samples REUSE what is there, then fill the blanks" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const b = try itf.Module.createEmpty(t.allocator, "b");
    defer b.deinit();
    const p1 = [_]i16{ 1, 2, 3, 4 };
    const p2 = [_]i16{ 4, 3, 2, 1 };
    const p3 = [_]i16{ 7, 7, 7, 7 };
    _ = try a.appendSample("one", "", 8363, 1, &p1);
    _ = try a.appendSample("two", "", 8363, 1, &p2);
    _ = try a.appendSample("three", "", 8363, 1, &p3);
    // the target already holds "two" (under ANOTHER name — content is
    // what counts) at P02, and something else at P01 and P04
    _ = try b.appendSample("other", "", 8000, 1, &p1);
    _ = try b.appendSample("same as two", "", 8363, 1, &p2);
    _ = try b.appendSample("", "", 1, 1, &p3); // P03: different rate
    _ = try b.appendSample("busy", "", 8000, 1, &p2);
    var ins = itf.blankInstrument();
    ins.name = "set";
    ins.note_map[10].sample = 1;
    ins.note_map[20].sample = 2;
    ins.note_map[30].sample = 3;
    try clip.copyInstrument(&ins, a.samples);
    const p = planSamples(clip.carried, b.samples);
    try t.expectEqual(@as(usize, 2), p.fresh);
    try t.expectEqual(@as(usize, 0), p.short);
    // one -> the first blank (P05), two -> P02 reused, three -> P06
    try t.expectEqual(Landing{ .num = 5, .fresh = true }, p.land[0]);
    try t.expectEqual(Landing{ .num = 2, .fresh = false }, p.land[1]);
    try t.expectEqual(Landing{ .num = 6, .fresh = true }, p.land[2]);
    const landed = landInstrument(&clip.held.?.instrument, clip.carried, &p);
    try t.expectEqual(@as(u8, 5), landed.note_map[10].sample);
    try t.expectEqual(@as(u8, 2), landed.note_map[20].sample);
    try t.expectEqual(@as(u8, 6), landed.note_map[30].sample);
    try t.expectEqual(@as(u8, 0), landed.note_map[40].sample);
}

test "XXXII: no blank P## left refuses, and twins land once" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const p1 = [_]i16{ 3, 3 };
    const p2 = [_]i16{ 9, 9 };
    _ = try a.appendSample("a", "", 8363, 1, &p1);
    _ = try a.appendSample("b", "", 8363, 1, &p1); // a twin of P01
    _ = try a.appendSample("c", "", 8363, 1, &p2);
    var ins = itf.blankInstrument();
    ins.name = "i";
    ins.note_map[1].sample = 1;
    ins.note_map[2].sample = 2;
    ins.note_map[3].sample = 3;
    try clip.copyInstrument(&ins, a.samples);

    // a target with exactly ONE blank slot: the twins share it, the
    // third has nowhere — the plan says short, and the caller refuses
    var full: [4]itf.Sample = undefined;
    const busy = [_]i16{ 1, 0, 1, 0 };
    for (&full) |*s| s.* = pcmSample("busy", @constCast(&busy), 1234);
    full[2] = .{};
    const p = planSamples(clip.carried, &full);
    try t.expectEqual(@as(usize, 1), p.fresh);
    try t.expectEqual(@as(usize, 1), p.short);
    try t.expectEqual(Landing{ .num = 3, .fresh = true }, p.land[0]);
    try t.expectEqual(Landing{ .num = 3, .fresh = false }, p.land[1]);
    try t.expectEqual(@as(u8, 0), p.land[2].num);
}

test "XXXII: a K## carries its wavetable; the built-in table needs none" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    const a = try itf.Module.createEmpty(t.allocator, "a");
    defer a.deinit();
    const wt = [_]i16{ 0, 1000, 0, -1000, 0, 500, 0, -500 };
    _ = try a.appendSample("blank", "", 8363, 1, &wt);
    _ = try a.appendSample("table", "", 8363, 1, &wt);
    var k = duskm.defaultPatch();
    try clip.copyDusk(&k, a.samples);
    try t.expectEqual(@as(usize, 0), clip.carried.len); // $00: built-in
    k.sample = 2;
    try clip.copyDusk(&k, a.samples);
    try t.expectEqual(@as(usize, 1), clip.carried.len);
    try t.expectEqual(@as(u8, 2), clip.carried[0].num);

    // into a song with nothing: the first blank, the byte rewritten
    const b = try itf.Module.createEmpty(t.allocator, "b");
    defer b.deinit();
    const p = planSamples(clip.carried, b.samples);
    try t.expectEqual(@as(u8, 1), landDusk(&clip.held.?.dusk, &p).sample);
    // ... into the song it came from: its own P02, nothing moves
    const q = planSamples(clip.carried, a.samples);
    try t.expectEqual(@as(usize, 0), q.fresh);
    try t.expectEqual(@as(u8, 2), landDusk(&clip.held.?.dusk, &q).sample);

    // a K## reading an EMPTY slot refuses the copy, and keeps the clip
    k.sample = 9;
    try t.expectError(error.NoWavetable, clip.copyDusk(&k, a.samples));
    try t.expectEqual(@as(u8, 2), clip.held.?.dusk.sample);
    // another engine's patch travels as it is, its byte untouched
    k.engine = duskm.ENGINE_DUSK_V1 +% 1;
    try clip.copyDusk(&k, a.samples);
    try t.expectEqual(@as(usize, 0), clip.carried.len);
}

/// insimport's own shape: one WF-arp row, the PW table right after it.
fn mkSw(name: []const u8, row: [3]u8, chord: u8) swinst.SwInstrument {
    var inst = swinst.SwInstrument{ .data = @splat(0xFF), .size = 0, .name = @splat(' ') };
    @memcpy(inst.name[0..name.len], name);
    @memset(inst.data[0..swinst.WF_TABLE], 0);
    inst.data[swinst.OFF_DEF_CHORD] = chord;
    const wf = swinst.WF_TABLE;
    @memcpy(inst.data[wf..][0..3], &row);
    inst.data[wf + 3] = 0xFF;
    inst.data[swinst.OFF_PW_PTR] = wf + 4;
    inst.size = wf + 4;
    return inst;
}

test "XXXIV.3: the chord travels — used where it is, else a free number, else it stays behind" {
    var clip = Clip.init(t.allocator);
    defer clip.deinit();
    // a WF-arp row calling CURCHORD ($7F) with byte $08 = chord 2
    const inst = mkSw("arps", .{ 0x51, 0x7F, 0x00 }, 2);
    try t.expect(insimport.callsChord(&inst));
    const home = [_]u8{ 0x00, 0x7F, 0x00, 0x04, 0x07, 0x7F }; // chord 2 = 0 4 7
    try clip.copySw(&inst, "arps.swi", &home);
    try t.expectEqual(Family.sw, clip.family().?);
    try t.expectEqualStrings("arps.swi", clip.held.?.sw.label);
    const sw = &clip.held.?.sw;
    var out: [swmod.CHORDS_CAP]u8 = undefined;

    // the same song: nothing moves — not even with a twin at a LOWER number
    const twins = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x04, 0x07, 0x7F };
    for ([_][]const u8{ &home, &twins }) |c| {
        const p = planChord(sw, c, &out);
        try t.expect(std.meta.eql(inst, p.inst));
        try t.expectEqual(@as(?[]const u8, null), p.chords);
        try t.expectEqual(@as(?u8, null), p.chord_dst);
    }
    // another song has it under another number: that one is used
    const theirs = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x03, 0x07, 0x7F };
    const used = planChord(sw, &theirs, &out);
    try t.expect(used.reused and used.chords == null);
    try t.expectEqual(@as(u8, 1), used.chord_dst.?);
    try t.expectEqual(@as(u8, 1), used.inst.data[swinst.OFF_DEF_CHORD]);
    // the song does not have it: the lowest free number, behind what is there
    const other = [_]u8{ 0x00, 0x03, 0x07, 0x7F };
    const new = planChord(sw, &other, &out);
    try t.expect(!new.reused);
    try t.expectEqual(@as(u8, 2), new.chord_dst.?);
    try t.expectEqualSlices(u8, &(other ++ [_]u8{ 0x00, 0x04, 0x07, 0x7F }), new.chords.?);
    // ... and an empty table takes it as chord 1
    const first = planChord(sw, &.{}, &out);
    try t.expectEqual(@as(u8, 1), first.chord_dst.?);
    try t.expectEqualSlices(u8, &.{ 0x00, 0x04, 0x07, 0x7F }, first.chords.?);
    // all 32 numbers taken: the instrument as it was, and the plan says so
    var full: [chordedit.MAX_CHORD * 2]u8 = undefined;
    for (0..chordedit.MAX_CHORD) |i| full[i * 2 ..][0..2].* = .{ 0x01, 0x7F };
    const none = planChord(sw, &full, &out);
    try t.expect(none.full != null and none.chords == null);
    try t.expect(std.meta.eql(inst, none.inst));

    // an instrument that never runs its chord brings none
    const plain = mkSw("plain", .{ 0x81, 0xC8, 0x00 }, 2);
    try clip.copySw(&plain, "", &home);
    try t.expectEqual(@as(?Chord, null), clip.held.?.sw.chord);
    try t.expect(std.meta.eql(plain, planChord(&clip.held.?.sw, &other, &out).inst));
}
