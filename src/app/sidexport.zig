//! EXPORT .SID: the song's SID half as a C64 music file. A module goes in as it is, SID columns
//! become one first (`swexport`), and Hermit's SID-Maker (src/sidmaker/) makes the .sid.
//!
//! Most of this file is about what is NOT in it: a .sid has no samples, no mixer, and one tempo.
//! `Report` knows it, and the command line and the box after an export take their words from here.

const std = @import("std");
const duet = @import("duet");
const sidmaker = @import("sidmaker");
const itf = duet.it.format;
const sidrig = duet.sid.rig;
const swmod = duet.sid.swmod;
const sww = duet.sid.swwriter;
const swexport = duet.sid.swexport;
const Song = duet.Song;

/// The `---` in an order list. It ends the song, whatever stands behind it.
const ORD_END = 0xFF;

/// The .sid's third line, "released", 31 characters: the year of the export and who made the song.
pub fn released(buf: *[31]u8, seconds: i64, author: []const u8) []const u8 {
    const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(@max(seconds, 0)) }).getEpochDay();
    const year = std.fmt.bufPrint(buf, "{d} ", .{day.calculateYearDay().year}) catch unreachable;
    const n = @min(author.len, buf.len - year.len);
    for (buf[year.len..][0..n], author[0..n]) |*to, c| to.* = std.ascii.toUpper(c);
    return std.mem.trimRight(u8, buf[0 .. year.len + n], " ");
}

/// A pattern may be fuller here than in a .swm: SID-Wizard's editor holds 249 bytes, and nobody
/// opens a .sid in it.
const PATTERN_BYTES = 255;

pub const CREDIT = "Made by SID-Maker, out of Hermit's SID-Wizard.";

pub const Error = swexport.BuildError || sww.Error || sidmaker.Error || error{NoSid};

pub const Made = struct {
    /// The file, the caller's to free.
    sid: []u8,
    report: Report,
};

/// Is there anything to make a .sid of: a module, or a chip with its columns?
pub fn has(song: *const Song) bool {
    return song.sw_module != null or (song.module != null and song.sid_chan_count > 0);
}

pub fn make(gpa: std.mem.Allocator, song: *const Song) Error!Made {
    if (!has(song)) return error.NoSid;
    var r: Report = .{ .sids = if (song.sw_module) |sm| @intCast(sm.layout.chips) else @intCast(chipCount(song.rig)) };
    if (song.module) |m| r.time = .of(m, song);
    r.missing = missingOf(song);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const mem = arena.allocator();
    var chip: usize = 0;
    for (song.rig.chips) |c| {
        // a module's chips are the first ones of the rig, a duet's those that are on
        if (chip == r.sids or (c.model == null and song.sw_module == null)) continue;
        if (c.pan != 0) r.missing.insert(.pan);
        r.chips[chip] = c.model orelse .mos8580;
        chip += 1;
    }
    const module = if (song.sw_module) |sm| blk: {
        r.per_tick = sm.header.fspeed;
        break :blk try sww.writeUpTo(mem, sm, PATTERN_BYTES);
    } else blk: {
        // `build` takes every entry of the order list, and DUET plays none behind the first
        // `---` and none that names a pattern the song does not have
        var m = song.module.?.*;
        var orders: std.ArrayList(u8) = try .initCapacity(mem, m.orders.len);
        for (m.orders) |o| {
            if (o == ORD_END) break;
            if (o < m.patternSpan()) orders.appendAssumeCapacity(o);
        }
        m.orders = orders.items;
        r.columns = true;
        var cb: [swmod.MAX_TRACKS]u8 = undefined;
        var ib: [40]u8 = undefined;
        const sm = try swexport.build(mem, &m, channels(song.rig, &cb), song.swi_pool.insts, .{
            .speed = r.time.speed,
            .author = infoLine(&ib, &m, song.author()),
            .chords = song.chords,
        }, &r.stats);
        if (r.stats.dropped_duet_fx > 0) r.missing.insert(.sends);
        break :blk try sww.writeUpTo(mem, sm, PATTERN_BYTES);
    };
    var rb: [31]u8 = undefined;
    const by = if (song.sw_module) |sm| swmod.infoAuthor(&sm.header) else song.author();
    const sid = try sidmaker.make(gpa, module, .{ .chips = r.chips, .bpm = r.time.bpm, .released = released(&rb, std.time.timestamp(), std.mem.trim(u8, by, " ")) });
    r.bytes = sid.len;
    return .{ .sid = sid, .report = r };
}

// ---------------------------------------------------------------- the SID columns

/// The columns of every chip that is on, chip by chip, voice by voice: the order SID-Wizard keeps
/// its orderlists in (SWMconvert.c, GenerateSWS). How many there are picks the format, three for a
/// .swm, six for an .sws.
///
/// A chip that is off is left out, and the next one moves up: off means silent, and its columns
/// would come back in the file. A voice without a column (`--sid-channels 4,5`) stays as an empty
/// track, because a voice's place in its chip is hardware: voice 3's filter is not voice 2's.
pub fn channels(r: sidrig.Rig, out: *[swmod.MAX_TRACKS]u8) []const u8 {
    var n: usize = 0;
    for (0..sidrig.MAX_SIDS) |c| {
        if (!r.active(c)) continue;
        for (r.chips[c].chans) |ch| {
            if (n >= out.len) break;
            out[n] = ch;
            n += 1;
        }
    }
    return out[0..n];
}

/// How many chips are on, one at least: which of the four formats a duet's SID columns become.
pub fn chipCount(r: ?sidrig.Rig) usize {
    const rr = r orelse return 1;
    return @max(rr.activeCount(), 1);
}

/// The module's 40 characters, SID-Wizard's way: "AUTHOR:TITLE" when the project has an author,
/// or the title alone.
pub fn infoLine(buf: *[40]u8, m: *const itf.Module, author: []const u8) []const u8 {
    var n: usize = 0;
    for ([_][]const u8{ author, if (author.len > 0) ":" else "", if (m.name.len > 0) m.name else "UNTITLED" }) |part|
        for (part[0..@min(part.len, buf.len - n)]) |c| {
            buf[n] = std.ascii.toUpper(c);
            n += 1;
        };
    return buf[0..n];
}

// ---------------------------------------------------------------- what is in it, and what is not

/// What the .it does with the time. A .sid has one tempo, and a duet's rows one length.
const Time = struct {
    bpm: u8 = 125,
    speed: u8 = 6,
    bpm_moves: bool = false,
    speed_moves: bool = false,
    /// Jumps, breaks, loops, and rows that wait.
    jumps: usize = 0,

    const FX_A = 1;
    const FX_B = 2;
    const FX_C = 3;
    const FX_S = 'S' - 'A' + 1;
    const FX_T = 'T' - 'A' + 1;

    /// What stands on the song's first row counts as where it starts. The effects of a SID column
    /// are SID-Wizard's, and only Txx is the .it's; DUST and DUSK columns have none of these.
    fn of(m: *const itf.Module, song: *const Song) Time {
        const rig = &song.rig;
        const sid = if (song.sw_module == null) rig.sdMask() else 0;
        const deaf = rig.dustMask() | rig.duskMask() | (rig.silentMask() & ~sid);
        var self: Time = .{ .bpm = m.tempo, .speed = m.speed };
        var last: usize = 0;
        for (m.orders, 0..) |o, i| {
            if (o == ORD_END) break;
            if (o < m.patternSpan()) last = i;
        }
        var first = true;
        var seen: [256]bool = @splat(false);
        for (m.orders, 0..) |o, i| {
            if (o == ORD_END) break;
            if (o >= m.patternSpan() or seen[o]) continue;
            seen[o] = true;
            const p = &m.patterns[o];
            for (0..p.rows) |row| {
                const at_end = row + 1 == p.rows;
                for (0..itf.MAX_CHANNELS) |c| {
                    if (deaf >> @intCast(c) & 1 != 0) continue;
                    const cell = p.at(row, c);
                    const x = cell.fxparam;
                    if (cell.fx == FX_T) {
                        if (first and x >= 0x20) self.bpm = x else if (x != 0 and x != self.bpm) self.bpm_moves = true;
                        continue;
                    }
                    if (sid >> @intCast(c) & 1 != 0) continue;
                    switch (cell.fx) {
                        FX_A => if (x != 0) {
                            if (first) self.speed = x else if (x != self.speed) self.speed_moves = true;
                        },
                        // back to the top from the end is where a .sid goes anyway
                        FX_B => self.jumps += @intFromBool(!(at_end and i == last and x == 0)),
                        FX_C => self.jumps += @intFromBool(!(at_end and x == 0)),
                        FX_S => switch (x >> 4) {
                            0x6, 0xB, 0xE => self.jumps += @intFromBool(x & 15 != 0),
                            else => {},
                        },
                        else => {},
                    }
                }
                first = false;
            }
        }
        return self;
    }
};

const Missing = enum {
    samples,
    dust,
    dusk,
    pan,
    mixer,
    sends,

    fn word(self: Missing) []const u8 {
        return switch (self) {
            .samples => "SAMPLES",
            .dust => "DUST",
            .dusk => "DUSK",
            .pan => "PAN",
            .mixer => "MIXER and FX",
            .sends => "SENDS",
        };
    }
};

/// Only what the song has: a duet without samples does not miss them.
fn missingOf(song: *const Song) std.EnumSet(Missing) {
    var set: std.EnumSet(Missing) = .{};
    const rig = &song.rig;
    if (song.module) |m| {
        const samples = if (song.sw_module != null) ~@as(u64, 0) else ~rig.notSamples();
        for ([_]Missing{ .samples, .dust, .dusk }, [_]u64{ samples, rig.dustMask(), rig.duskMask() }) |what, mask| {
            if (m.channelsWithCells(mask) > 0) set.insert(what);
        }
    }
    if (!song.room.virgin() or song.sid_mute != 0) set.insert(.mixer);
    return set;
}

pub const Report = struct {
    sids: u8 = 1,
    chips: [4]sidmaker.Model = @splat(.mos8580),
    bytes: usize = 0,
    /// SID columns became the module, and their rows are the .it's: its time was theirs.
    columns: bool = false,
    /// The player's calls in one tick, more than one in a multispeed tune.
    per_tick: u8 = 1,
    time: Time = .{},
    missing: std.EnumSet(Missing) = .{},
    stats: swexport.Stats = .{},

    /// `2 SIDs, 8580 + 6581, 8714 bytes, 136 BPM = 54.40 Hz`
    pub fn facts(self: *const Report, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        self.write(&w) catch {};
        return w.buffered();
    }

    fn write(self: *const Report, w: *std.Io.Writer) !void {
        try w.print("{d} SID{s}, ", .{ self.sids, if (self.sids == 1) "" else "s" });
        const chips = self.chips[0..self.sids];
        for (chips[0..if (std.mem.allEqual(sidmaker.Model, chips, chips[0])) 1 else chips.len], 0..) |c, i|
            try w.print("{s}{s}", .{ if (i == 0) "" else " + ", c.name() });
        try w.print(", {d} bytes, ", .{self.bytes});
        const hz = sidmaker.calls(self.time.bpm);
        if (self.time.bpm == 125) try w.writeAll("50 Hz") else try w.print("{d} BPM = {d}.{d:0>2} Hz", .{ self.time.bpm, hz / 100, hz % 100 });
        if (self.per_tick > 1) try w.print(" x {d}", .{self.per_tick});
    }

    /// `SAMPLES, DUST, PAN`, or "" when all of the song is in the file.
    pub fn left(self: *const Report, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var it = self.missing.iterator();
        while (it.next()) |what| w.print("{s}{s}", .{ if (w.end == 0) "" else ", ", what.word() }) catch break;
        return w.buffered();
    }

    pub const NOTES = 5;

    /// ... and what has no word but a sentence of its own, null = it does not apply.
    pub fn note(self: *const Report, i: usize, buf: []u8) ?[]const u8 {
        const time = self.time;
        const speed = time.speed_moves and self.columns;
        const s = struct {
            fn s(n: usize) []const u8 {
                return if (n == 1) "" else "s";
            }
        }.s;
        return switch (i) {
            0 => if (time.bpm_moves and speed)
                "Tempo and speed change in the song: the file keeps the first ones."
            else if (time.bpm_moves)
                "The tempo changes in the song: the file keeps the first one."
            else if (speed)
                "The speed changes in the song: the file keeps the first one."
            else
                null,
            1 => if (time.jumps == 0 or !self.columns) null else std.fmt.bufPrint(buf, "{d} jump{s}, loop{s} or row delay{s} of the .it: not followed.", .{
                time.jumps, s(time.jumps), s(time.jumps), s(time.jumps),
            }) catch null,
            2 => if (self.stats.dropped_tempo_fx == 0) null else std.fmt.bufPrint(buf, "{d} note delay{s} or tempo FX in the SID columns: left out.", .{
                self.stats.dropped_tempo_fx, s(self.stats.dropped_tempo_fx),
            }) catch null,
            3 => if (self.stats.dropped_chip_fx == 0) null else std.fmt.bufPrint(buf, "{d} filter FX past SID 1: left out, they would go to SID 1.", .{
                self.stats.dropped_chip_fx,
            }) catch null,
            4 => if (self.sids == 4) "4 SIDs: WebSid's format. sidplayfp and VICE 3.9 do not open it." else null,
            else => null,
        };
    }
};

/// Why there is no .sid, short enough for the top row. "" = an error of the system's own.
pub fn refusal(buf: []u8, err: anyerror, song: *const Song) []const u8 {
    const sids = if (song.sw_module) |sm| sm.layout.chips else chipCount(song.rig);
    const speed = if (song.module) |m| Time.of(m, song).speed else 0;
    return switch (err) {
        error.NoSid, error.NoSidChannels => "no SID half here: switch a SID chip on, or load a .swm",
        error.TooManyInstruments => std.fmt.bufPrint(buf, "{d} instruments, and a {d}SID tune holds {d}", .{ song.swi_pool.count(), sids, swexport.instCap(sids) }),
        error.TooManyPatterns => "the SID columns need more than SID-Wizard's 127 patterns",
        error.PatternTooLong => "a pattern has more than SID-Wizard's 248 rows",
        error.PatternTooBig => std.fmt.bufPrint(buf, "a pattern is too full: more than {d} bytes", .{PATTERN_BYTES}),
        error.SequenceTooLong => "the orderlist is longer than SID-Wizard's",
        error.SpeedOutOfRange => std.fmt.bufPrint(buf, "speed {d}, and SID-Wizard takes 3 to 127", .{speed}),
        error.TooBig => "the tune is too big for SID-Maker",
        error.TooSlow => std.fmt.bufPrint(buf, "{d} BPM, and a C64 counts no slower than 38", .{Time.of(song.module.?, song).bpm}),
        error.NoAnswer => "SID-Maker did not come to an end",
        error.NotAModule => "SID-Maker does not know this module",
        error.UnencodableRow => "a note that SID-Wizard has no byte for",
        else => "",
    } catch "";
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "released: the year and the author, in capitals, 31 characters at most" {
    var buf: [31]u8 = undefined;
    try t.expectEqualStrings("2026 M64", released(&buf, 1798743599, "m64")); // 2026-12-31 18:59:59 UTC
    try t.expectEqualStrings("2027 M64", released(&buf, 1798761600, "M64")); // midnight
    try t.expectEqualStrings("2027", released(&buf, 1798761600, ""));
    try t.expectEqualStrings("2024 " ++ "X" ** 26, released(&buf, 1709164800, "x" ** 40)); // 29 February
}

/// A duet of two patterns with `chips` on, SID notes in the first chip and one sample.
fn duetOf(chips: []const ?sidmaker.Model) !*Song {
    const song = try Song.create(t.allocator);
    errdefer song.destroy();
    const m = try itf.Module.createEmpty(t.allocator, "Two Suns");
    song.module = m;
    m.speed = 6;
    m.tempo = 125;
    for (0..2) |p| try m.materializePattern(p);
    try t.expect(m.setOrders(&.{ 0, 1, 0, ORD_END, 1 }));
    var rig = sidrig.Rig.init();
    for (chips, 0..) |c, i| try rig.setModel(i, c);
    song.setRig(rig);
    for (chips, rig.chips[0..chips.len]) |c, at| if (c != null) {
        put(m, 0, 0, at.chans[0], .{ .note = 49, .ins = 1 });
    };
    return song;
}

fn put(m: *itf.Module, pattern: usize, row: usize, chan: usize, cell: itf.Cell) void {
    m.patterns[pattern].cells[row * itf.MAX_CHANNELS + chan] = cell;
}

const T = Time.FX_T;
const A = Time.FX_A;

test "the tempo is the one the song starts with, and what moves it later is said" {
    const Case = struct {
        cells: []const struct { u8, u8, u8, u8, u8 } = &.{}, // pattern, row, channel, effect, value
        bpm: u8 = 125,
        speed: u8 = 6,
        note: ?[]const u8 = null,
        jumps: ?[]const u8 = null,
    };
    const keeps = " in the song: the file keeps the first one.";
    for ([_]Case{
        .{},
        .{ .cells = &.{.{ 0, 0, 0, T, 136 }}, .bpm = 136 },
        .{ .cells = &.{ .{ 0, 0, 0, T, 136 }, .{ 1, 9, 2, T, 136 } }, .bpm = 136 },
        .{ .cells = &.{ .{ 0, 0, 1, A, 5 }, .{ 0, 1, 1, A, 5 } }, .speed = 5 },
        .{ .cells = &.{.{ 0, 1, 0, T, 136 }}, .note = "The tempo changes" ++ keeps },
        .{ .cells = &.{.{ 1, 0, 0, T, 0x02 }}, .note = "The tempo changes" ++ keeps }, // a slide
        .{ .cells = &.{.{ 1, 0, 0, T, 0 }} },
        .{ .cells = &.{.{ 1, 0, 0, A, 3 }}, .note = "The speed changes" ++ keeps },
        .{ .cells = &.{ .{ 1, 0, 0, A, 3 }, .{ 1, 0, 1, T, 99 } }, .note = "Tempo and speed change in the song: the file keeps the first ones." },
        // Txx in a SID column is the .it's, and $01 there is SID-Wizard's
        .{ .cells = &.{.{ 1, 0, 52, T, 99 }}, .note = "The tempo changes" ++ keeps },
        .{ .cells = &.{.{ 1, 0, 52, A, 3 }} },
        // back to the top on the last row, and a break where the pattern ends, change nothing
        .{ .cells = &.{ .{ 1, 63, 0, Time.FX_C, 0 }, .{ 1, 5, 0, Time.FX_S, 0xB0 }, .{ 1, 5, 1, Time.FX_S, 0x80 } } },
        .{ .cells = &.{.{ 1, 7, 0, Time.FX_C, 0 }}, .jumps = "1 jump, loop or row delay of the .it: not followed." },
        .{ .cells = &.{ .{ 1, 7, 0, Time.FX_B, 0 }, .{ 0, 5, 0, Time.FX_S, 0xB2 }, .{ 0, 6, 0, Time.FX_S, 0xE1 } }, .jumps = "3 jumps, loops or row delays of the .it: not followed." },
    }) |c| {
        const song = try duetOf(&.{.mos8580});
        defer song.destroy();
        for (c.cells) |x| put(song.module.?, x[0], x[1], x[2], .{ .fx = x[3], .fxparam = x[4] });
        const made = try make(t.allocator, song);
        defer t.allocator.free(made.sid);
        const r = &made.report;
        try t.expectEqual(c.bpm, r.time.bpm);
        try t.expectEqual(c.speed, r.time.speed);
        var buf: [100]u8 = undefined;
        for ([_]?[]const u8{ c.note, c.jumps }, 0..) |want, i| {
            const got = r.note(i, &buf);
            if (want) |w| try t.expectEqualStrings(w, got orelse "nothing") else try t.expectEqual(null, got);
        }
        // the timer is there when the tempo asks for it
        try t.expectEqual(c.bpm != 125, made.sid[0x15] != 0);
    }
}

test "what is not in the .sid is said, and only what the song has" {
    const song = try duetOf(&.{ .mos6581, .mos8580 });
    defer song.destroy();
    const m = song.module.?;
    var buf: [100]u8 = undefined;
    const say = struct {
        fn say(s: *const Song, left: []const u8, b: []u8) !Report {
            const made = try make(t.allocator, s);
            defer t.allocator.free(made.sid);
            try t.expectEqualStrings(left, made.report.left(b));
            return made.report;
        }
    }.say;
    const r = try say(song, "", &buf);
    var want: [100]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&want, "2 SIDs, 6581 + 8580, {d} bytes, 50 Hz", .{r.bytes}), r.facts(&buf));

    put(m, 0, 0, 0, .{ .note = 61, .ins = 1 });
    _ = try say(song, "SAMPLES", &buf);
    var rig = song.rig;
    try rig.setDust(0, true);
    try rig.setDusk(0, true);
    song.setRig(rig);
    _ = try say(song, "SAMPLES", &buf); // switched on, and nothing in them
    put(m, 1, 0, sidrig.DUST_BASE, .{ .note = 61 });
    put(m, 1, 0, sidrig.DUSK_BASE, .{ .note = 61 });
    try rig.setPan(1, -50);
    song.setRig(rig);
    song.room.master.fader.db = -3;
    put(m, 1, 0, song.rig.chips[0].chans[1], .{ .fx = duet.audio.fx.SD_SEND_FX[0], .fxparam = 40 });
    put(m, 1, 1, song.rig.chips[0].chans[1], .{ .fx = Time.FX_S, .fxparam = 0xD2 });
    put(m, 1, 1, song.rig.chips[1].chans[1], .{ .fx = 0x0B, .fxparam = 2 });
    m.tempo = 136;
    const all = try say(song, "SAMPLES, DUST, DUSK, PAN, MIXER and FX, SENDS", &buf);
    try t.expectEqualStrings("136 BPM = 54.40 Hz", all.facts(&buf)[all.facts(&buf).len - 18 ..]);
    try t.expectEqualStrings("1 note delay or tempo FX in the SID columns: left out.", all.note(2, &buf).?);
    try t.expectEqualStrings("1 filter FX past SID 1: left out, they would go to SID 1.", all.note(3, &buf).?);
}

test "a chip that is off is not in the file, and a module brings its own" {
    const song = try duetOf(&.{ .mos8580, null, .mos6581 });
    defer song.destroy();
    const made = try make(t.allocator, song);
    defer t.allocator.free(made.sid);
    try t.expectEqual(2, made.report.sids);
    try t.expectEqual(0x60, made.sid[0x77] & 0xF0); // an 8580, and a 6581 behind it
    try t.expectEqualStrings("TWO SUNS", std.mem.sliceTo(made.sid[0x16..], 0));

    // a module beside samples: its own notes, the .it's tempo, and no word of the .it's rows
    song.clearRig();
    song.setSwm(try swmod.createTemplate(t.allocator, 3));
    song.adoptSwmChips();
    song.module.?.tempo = 100;
    put(song.module.?, 1, 7, 0, .{ .fx = Time.FX_C });
    put(song.module.?, 1, 8, 0, .{ .fx = A, .fxparam = 3 });
    const co = try make(t.allocator, song);
    defer t.allocator.free(co.sid);
    var buf: [100]u8 = undefined;
    try t.expectEqual(3, co.report.sids);
    try t.expectEqual(100, co.report.time.bpm);
    try t.expectEqualStrings("SAMPLES", co.report.left(&buf));
    for (0..Report.NOTES) |i| try t.expectEqual(null, co.report.note(i, &buf));
}

test "the order list goes in as DUET plays it: nothing behind ---, no pattern there is not" {
    var sids: [2][]u8 = undefined;
    for (&sids, [_][]const u8{ &.{ 0, 1, 0, ORD_END }, &.{ 0, 0xFE, 1, 150, 0, ORD_END, 1, 1 } }) |*sid, orders| {
        const song = try duetOf(&.{.mos8580});
        defer song.destroy();
        song.module.?.declared_patterns = 2;
        try t.expect(song.module.?.setOrders(orders));
        sid.* = (try make(t.allocator, song)).sid;
    }
    defer for (sids) |sid| t.allocator.free(sid);
    try t.expectEqualSlices(u8, sids[0], sids[1]);
}

test "a pattern too full for a .swm still goes into a .sid" {
    const song = try duetOf(&.{.mos8580});
    defer song.destroy();
    const chan = song.rig.chips[0].chans[0];
    // note, instrument, effect and value: four bytes a row, and one at the end
    const full = itf.Cell{ .note = 49, .ins = 1, .fx = 3, .fxparam = 0x40 };
    for (0..63) |row| put(song.module.?, 0, row, chan, full); // 63 * 4 + 1 empty + 1 = 254
    var made = try make(t.allocator, song);
    t.allocator.free(made.sid);
    put(song.module.?, 0, 63, chan, full); // 257
    try t.expectError(error.PatternTooBig, make(t.allocator, song));
    put(song.module.?, 0, 63, chan, .{ .note = 49, .ins = 1 }); // 255
    made = try make(t.allocator, song);
    t.allocator.free(made.sid);
}

test "no .sid, and the reason" {
    var buf: [100]u8 = undefined;
    const Case = struct { err: anyerror, says: []const u8, slow: u8 = 125, speed: u8 = 6 };
    for ([_]Case{
        .{ .err = error.TooSlow, .says = "37 BPM, and a C64 counts no slower than 38", .slow = 37 },
        .{ .err = error.SpeedOutOfRange, .says = "speed 2, and SID-Wizard takes 3 to 127", .speed = 2 },
    }) |c| {
        const song = try duetOf(&.{.mos8580});
        defer song.destroy();
        song.module.?.tempo = c.slow;
        song.module.?.speed = c.speed;
        try t.expectError(c.err, make(t.allocator, song));
        try t.expectEqualStrings(c.says, refusal(&buf, c.err, song));
    }
    const none = try duetOf(&.{});
    defer none.destroy();
    try t.expect(!has(none));
    try t.expectError(error.NoSid, make(t.allocator, none));
    // every reason of our own has words that fit the top row of 80 columns
    for ([_]anyerror{ error.NoSid, error.TooManyInstruments, error.TooManyPatterns, error.PatternTooLong, error.PatternTooBig, error.SequenceTooLong, error.SpeedOutOfRange, error.TooBig, error.TooSlow, error.NoAnswer, error.NotAModule, error.UnencodableRow }) |err| {
        const words = refusal(&buf, err, none);
        try t.expect(words.len > 0 and words.len <= 58);
    }
    try t.expectEqualStrings("", refusal(&buf, error.AccessDenied, none));
}
