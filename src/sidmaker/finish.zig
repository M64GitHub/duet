//! What DUET changes in a .sid that SID-Maker has written. Four things, and the player and the
//! tune are none of them:
//!
//!   the names     SID-Maker cuts AUTHOR:TITLE at the colon and leaves the spaces around both
//!   the chips     SID-Maker writes one model for all SIDs, DUET has one for each
//!   the version   a header has a third SID from version 4 on, and SID-Maker writes 3: sidplayfp and
//!                 VICE play two SIDs of such a file
//!   the tempo     a .sid is called fifty times a second, a song in DUET as often as its tempo says
//!
//! A .sid starts with a header, all numbers in it with the high byte first:
//!   $04 version   $06 where the header ends   $08 load address, 0 = the first two bytes behind it
//!   $0A init   $0C play   $0E subtunes   $12 a bit for each subtune, 1 = the CIA's timer calls it
//!   $16 title   $36 author   $56 released, 32 characters each   $76 the chips ($7A on: more SIDs)

const std = @import("std");
const sidmaker = @import("sidmaker.zig");
const Model = sidmaker.Model;
const Error = sidmaker.Error;
const swmod = @import("duet").sid.swmod;
const sww = @import("duet").sid.swwriter;

/// The .sid, finished, the caller's to free. `chips`: one for each SID of the tune, or more.
pub fn all(gpa: std.mem.Allocator, sid: []const u8, chips: []const Model, bpm: u8) Error![]u8 {
    const speed = try multispeed(sid);
    const timed = bpm != 125;
    const count = if (timed) timer(bpm, if (speed) |s| s.calls else 1) orelse return error.TooSlow else 0;
    const start = if (timed and speed == null) START.len else 0;
    const out = try gpa.alloc(u8, sid.len + start);
    const data = word(sid, 0x06);
    @memcpy(out[0..data], sid[0..data]);
    @memcpy(out[data + start ..], sid[data..]);

    trim(out[0x16..][0..32]);
    trim(out[0x36..][0..32]);
    setChips(out, chips);
    if (out[0x05] == 3 and out[0x7B] != 0) out[0x05] = 4;
    if (!timed) return out;
    if (speed) |s| {
        out[s.high] = @truncate(count >> 8);
        out[s.low] = @truncate(count);
    } else setStart(out, count);
    return out;
}

fn word(sid: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, sid[at..][0..2], .big);
}

/// A field of 32 characters without the spaces around the words.
fn trim(field: *[32]u8) void {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    const words = std.mem.trim(u8, field[0..end], " ");
    std.mem.copyForwards(u8, field, words);
    @memset(field[words.len..], 0);
}

/// Two bits for each SID: 1 is a 6581, 2 an 8580. Up to three SIDs share one number, with four
/// each has a byte of its own.
fn setChips(sid: []u8, chips: []const Model) void {
    const four = sid[0x05] == 0x4E;
    const sids: usize = if (four) 4 else 1 + @as(usize, @intFromBool(sid[0x05] >= 3 and sid[0x7A] != 0)) + @intFromBool(sid[0x05] >= 3 and sid[0x7B] != 0);
    for (chips[0..sids], 0..) |c, i| {
        const bits: u16 = if (c == .mos6581) 1 else 2;
        if (four) {
            const at = 0x77 + 2 * i + 2 * @as(usize, @intFromBool(i > 0));
            sid[at] = sid[at] & 0xCF | @as(u8, @intCast(bits)) << 4;
        } else {
            const by: u4 = @intCast(4 + 2 * i);
            const flags = sid[0x76..][0..2];
            std.mem.writeInt(u16, flags, std.mem.readInt(u16, flags, .big) & ~(@as(u16, 3) << by) | bits << by, .big);
        }
    }
}

// the tempo -----------------------------------------------------------------------------

/// A PAL C64's cycles in the 2.5 seconds that `bpm` ticks take at each tempo.
const CYCLES = 985248 * 5 / 2;

/// What a C64's timer counts down from, to call a player `per_tick` times in each tick of a song
/// at `bpm`; null = more than its 16 bits hold.
pub fn timer(bpm: u8, per_tick: u8) ?u16 {
    const n = @as(u32, @max(bpm, 1)) * per_tick;
    return std.math.cast(u16, (CYCLES + n / 2) / n - 1);
}

/// Calls in 100 seconds, for a tune with one in each tick. At 125 a .sid follows the picture,
/// 312 lines of 63 cycles.
pub fn calls(bpm: u8) u32 {
    const cycles = if (bpm == 125) 312 * 63 else @as(u32, timer(bpm, 1) orelse return 0) + 1;
    return (985248 * 100 + cycles / 2) / cycles;
}

/// Stands before the player, sets the timer and goes on where the tune starts. The subtune is in
/// A and stays there.
const START = [_]u8{
    0xA2, 0, // LDX #high
    0x8E, 0x05, 0xDC, // STX $DC05
    0xA2, 0, // LDX #low
    0x8E, 0x04, 0xDC, // STX $DC04
    0x4C, 0, 0, // JMP init
};

/// `sid` has room for START where its data begins, before the load address.
fn setStart(sid: []u8, count: u16) void {
    const data = word(sid, 0x06);
    const load = std.mem.readInt(u16, sid[data + START.len ..][0..2], .little) - @as(u16, START.len);
    var code = START;
    code[1] = @intCast(count >> 8);
    code[6] = @truncate(count);
    std.mem.writeInt(u16, code[11..13], word(sid, 0x0A), .little);
    std.mem.writeInt(u16, sid[data..][0..2], load, .little);
    @memcpy(sid[data + 2 ..][0..code.len], &code);
    std.mem.writeInt(u16, sid[0x0A..][0..2], load, .big);
    @memset(sid[0x12..0x16], 0xFF);
}

const Multispeed = struct { calls: u8, high: usize, low: usize };

/// A tune with more than one call a tick has a start of SID-Maker's own, which looks the timer
/// up in two tables, by the number of calls. Where its entries stand in the file; null = one call.
///   LDY speed / LDX high,Y / STX $DC05 / LDX low,Y / STX $DC04
fn multispeed(sid: []const u8) Error!?Multispeed {
    if (sid[0x15] == 0) return null;
    const data = word(sid, 0x06);
    const load = std.mem.readInt(u16, sid[data..][0..2], .little);
    const code = sid[data + 2 ..];
    for ([_]usize{ 0, 3, 6, 7, 8, 9, 12, 13, 14 }, [_]u8{ 0xAC, 0xBE, 0x8E, 0x05, 0xDC, 0xBE, 0x8E, 0x04, 0xDC }) |at, b|
        if (code[at] != b) return error.NoAnswer;
    var in: [3]usize = undefined; // the speed, the tables: places in the file
    for (&in, [_]usize{ 1, 4, 10 }) |*to, at| {
        to.* = data + 2 + @as(usize, std.mem.readInt(u16, code[at..][0..2], .little) -% load);
        if (to.* + 8 >= sid.len) return error.NoAnswer;
    }
    const n = sid[in[0]];
    if (n < 2 or n > 8) return error.NoAnswer;
    return .{ .calls = n, .high = in[1] + n, .low = in[2] + n };
}

// ---------------------------------------------------------------- tests

const t = std.testing;
const C64 = @import("zig64");

fn corpus(name: []const u8) ![]u8 {
    var buf: [100]u8 = undefined;
    return std.fs.cwd().readFileAlloc(t.allocator, try std.fmt.bufPrint(&buf, "tests/corpus/swm/{s}", .{name}), 1 << 20);
}

test "the timer: a song's tempo in cycles, and what 16 bits do not hold" {
    // 985248 cycles a second, 136 * 2 / 5 ticks: 18111.2, and the timer counts down to 0
    try t.expectEqual(18110, timer(136, 1).?);
    try t.expectEqual(5440, calls(136));
    try t.expectEqual(5012, calls(125)); // the picture's
    try t.expectEqual(9658, timer(255, 1).?);
    // two calls a tick at 125 are Hermit's own number, but for the difference to the picture
    try t.expectEqual(9851, timer(125, 2).?);
    try t.expectEqual(64818, timer(38, 1).?);
    for ([_]u8{ 0, 1, 31, 32, 37 }) |bpm| try t.expectEqual(null, timer(bpm, 1));
    try t.expectEqual(38485, timer(32, 2).?);
    for (38..256) |bpm| {
        const hz = 985248.0 / (@as(f64, @floatFromInt(timer(@intCast(bpm), 1).?)) + 1);
        try t.expectApproxEqRel(@as(f64, @floatFromInt(bpm)) * 0.4, hz, 0.0001);
    }
}

test "the names: no spaces around them, all of them inside" {
    for ([_][2][]const u8{
        .{ " FEEL THE CONGA  BEAT     ", "FEEL THE CONGA  BEAT" },
        .{ "", "" },
        .{ "   ", "" },
        .{ "X" ** 32, "X" ** 32 },
        .{ " " ** 31 ++ "X", "X" },
    }) |c| {
        var field: [32]u8 = @splat(0);
        @memcpy(field[0..c[0].len], c[0]);
        trim(&field);
        try t.expectEqualStrings(c[1], field[0..c[1].len]);
        try t.expect(std.mem.allEqual(u8, field[c[1].len..], 0));
    }
}

test "the chips: each SID its own, and all alike is what SID-Maker writes; three SIDs are version 4" {
    const files = [_][]const u8{ "congabeat.swm", "chb-stickman.sws", "thizizda.swt", "4sid-example.swq" };
    // $76, $77, $7A to $7F: 6581 and 8580 in turn. The picture is PAL (4), SIDs 2 to 4 stand at
    // $D420, $D440 and $D460
    const mixed = [_][8]u8{
        .{ 0, 0x14, 0, 0, 0, 0x10, 0x4C, 0x9F },
        .{ 0, 0x94, 0x42, 0, 0, 0x10, 0x4C, 0x48 },
        .{ 1, 0x94, 0x42, 0x44, 0, 0x10, 0x4C, 0xDC },
        .{ 0, 0x14, 0x42, 0x60, 0x44, 0x90, 0x46, 0xE0 },
    };
    for (files, mixed, [_]u8{ 2, 3, 4, 0x4E }) |name, want, version| {
        const module = try corpus(name);
        defer t.allocator.free(module);
        for ([_]Model{ .mos6581, .mos8580 }) |model| {
            const theirs = try sidmaker.run(t.allocator, module, model, "");
            defer t.allocator.free(theirs);
            const ours = try sidmaker.make(t.allocator, module, .{ .chips = @splat(model) });
            defer t.allocator.free(ours);
            try t.expectEqual(version, ours[0x05]);
            theirs[0x05] = version;
            try t.expectEqualSlices(u8, theirs[0..0x16], ours[0..0x16]);
            try t.expectEqualSlices(u8, theirs[0x56..], ours[0x56..]);
        }
        const sid = try sidmaker.make(t.allocator, module, .{ .chips = .{ .mos6581, .mos8580, .mos6581, .mos8580 }, .released = "2026 M64" });
        defer t.allocator.free(sid);
        try t.expectEqualSlices(u8, want[0..2], sid[0x76..0x78]);
        try t.expectEqualSlices(u8, want[2..], sid[0x7A..0x80]);
        try t.expectEqualStrings("2026 M64" ++ "\x00" ** 24, sid[0x56..0x76]);
    }
}

/// A C64 that has the tune in its memory and has called its init.
fn started(sid: []const u8, subtune: u8) !*C64 {
    const c = try C64.init(t.allocator, .pal, 0);
    errdefer c.deinit(t.allocator);
    const data = word(sid, 0x06);
    const load = std.mem.readInt(u16, sid[data..][0..2], .little);
    @memcpy(c.mem.data[load..][0 .. sid.len - data - 2], sid[data + 2 ..]);
    c.cpu.a = subtune;
    if (!c.callWithLimit(word(sid, 0x0A), 100_000)) return error.NoEnd;
    return c;
}

test "the tempo: a start of our own, and behind it the tune as it was" {
    // the second one has a subtune more, and starts there: it goes through A
    for ([_]struct { []const u8, u8 }{ .{ "congabeat.swm", 0 }, .{ "congabeat.swm", 1 }, .{ "4sid-example.swq", 0 } }) |c| {
        const file = try corpus(c[0]);
        defer t.allocator.free(file);
        const m = try swmod.load(t.allocator, file);
        defer m.deinit();
        if (c[1] > 0) {
            _ = m.addSubtune().?;
            m.subtune_tempos[1] = .{ 0x84, 0x84 };
        }
        const module = try sww.write(t.allocator, m);
        defer t.allocator.free(module);

        const plain = try sidmaker.make(t.allocator, module, .{});
        defer t.allocator.free(plain);
        const sid = try sidmaker.make(t.allocator, module, .{ .bpm = 136 });
        defer t.allocator.free(sid);
        const data = word(sid, 0x06);
        try t.expectEqual(plain.len + 13, sid.len);
        try t.expectEqual(0x0FF3, word(sid, 0x0A));
        try t.expectEqual(0x1003, word(sid, 0x0C));
        try t.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF }, sid[0x12..0x16]);
        try t.expectEqualSlices(u8, &.{ 0xF3, 0x0F, 0xA2, 0x46, 0x8E, 0x05, 0xDC, 0xA2, 0xBE, 0x8E, 0x04, 0xDC, 0x4C, 0x00, 0x10 }, sid[data..][0..15]);
        try t.expectEqualSlices(u8, plain[data + 2 ..], sid[data + 15 ..]);

        const a = try started(plain, c[1]);
        defer a.deinit(t.allocator);
        const b = try started(sid, c[1]);
        defer b.deinit(t.allocator);
        try t.expectEqual(18110, std.mem.readInt(u16, b.mem.data[0xDC04..][0..2], .little));
        for (0..400) |_| {
            try t.expectEqualSlices(u8, a.mem.data[0x1000..0xD000], b.mem.data[0x1000..0xD000]);
            try t.expectEqualSlices(u8, a.mem.data[0xD400..0xD480], b.mem.data[0xD400..0xD480]);
            for ([_]*C64{ a, b }) |c64| if (!c64.callWithLimit(0x1003, 100_000)) return error.NoEnd;
        }
    }
}

test "the tempo of a tune with two calls a tick: SID-Maker's own timer, another number" {
    const module = try corpus("euphoria.swm");
    defer t.allocator.free(module);
    const plain = try sidmaker.make(t.allocator, module, .{});
    defer t.allocator.free(plain);
    var differ: usize = 0;
    // 32: too slow for one call a tick, two of them fit
    for ([_]u8{ 136, 32 }) |bpm| {
        const sid = try sidmaker.make(t.allocator, module, .{ .bpm = bpm });
        defer t.allocator.free(sid);
        try t.expectEqual(plain.len, sid.len);
        for (plain, sid) |x, y| differ += @intFromBool(x != y);
        const c = try started(sid, 0);
        defer c.deinit(t.allocator);
        try t.expectEqual(timer(bpm, 2).?, std.mem.readInt(u16, c.mem.data[0xDC04..][0..2], .little));
    }
    try t.expectEqual(4, differ);
    const c = try started(plain, 0);
    defer c.deinit(t.allocator);
    try t.expectEqual(312 * 63 / 2 - 1, std.mem.readInt(u16, c.mem.data[0xDC04..][0..2], .little));
}

test "a tempo no C64 can count is refused" {
    const module = try corpus("congabeat.swm");
    defer t.allocator.free(module);
    try t.expectError(error.TooSlow, sidmaker.make(t.allocator, module, .{ .bpm = 37 }));
    t.allocator.free(try sidmaker.make(t.allocator, module, .{ .bpm = 38 }));
}
