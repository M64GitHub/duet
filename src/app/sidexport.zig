//! EXPORT .SID: the song's SID half as a C64 music file. A module goes in as it is, SID columns
//! become one first (`swexport`), and Hermit's SID-Maker (src/sidmaker/) makes the .sid.
//!
//! Most of this file is about what is NOT in it: a .sid has no samples, no mixer, and one tempo.
//! `Report` knows it, and the command line, the box after an export and the line under the button
//! take their words from here.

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

/// The .sid's third line, "released", 31 characters at most. Empty: SID-Maker's own way.
pub const RELEASED = "";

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
        break :blk try sww.write(mem, sm);
    } else blk: {
        // `build` takes every order there is, and DUET stops at the first `---`
        var m = song.module.?.*;
        m.orders = m.orders[0 .. std.mem.indexOfScalar(u8, m.orders, ORD_END) orelse m.orders.len];
        r.columns = true;
        var cb: [swmod.MAX_TRACKS]u8 = undefined;
        var ib: [40]u8 = undefined;
        const sm = try swexport.build(mem, &m, channels(song.rig, &cb), song.swi_pool.insts, .{
            .speed = r.time.speed,
            .author = infoLine(&ib, &m, song.author()),
            .chords = song.chords,
        }, &r.stats);
        if (r.stats.dropped_duet_fx > 0) r.missing.insert(.sends);
        break :blk try sww.write(mem, sm);
    };
    const sid = try sidmaker.make(gpa, module, .{ .chips = r.chips, .bpm = r.time.bpm, .released = RELEASED });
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

    pub const NOTES = 4;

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
        error.PatternTooBig => "a pattern has more in it than SID-Wizard's 249 bytes",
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
