//! A MODULE'S CHIP, IN A SMALL FILE BESIDE IT (XXXIV.2e). SID-Wizard's module
//! format has no field for the SID it was written for, so `tune.swm.chip` says
//! it, in one line:
//!
//!   6581            every chip of the tune
//!   6581 8580       one value per chip, in chip order; the last one holds for
//!                   the chips the line does not reach
//!
//! ultimon writes the file beside its exports, DUET reads it and writes it.
//! Spaces, a Windows line end and a missing one are fine. What stands there and
//! is no chip counts as an 8580, the chip a module without a file opens on.
//! The order of the sources is main.zig's (`takeChipFile`).

const std = @import("std");
const duet = @import("duet");
const Save = @import("savefile.zig").Save;
const Mark = @import("seen.zig").Mark;

pub const Model = duet.sid.rig.Model;
pub const MAX = duet.sid.rig.MAX_SIDS;
pub const EXT = ".chip";
/// What a chip is when nothing says otherwise.
pub const DEFAULT: Model = .mos8580;

/// Room for the line; whatever comes after it is not read.
pub const Line = [256]u8;

pub const Chips = struct {
    models: [MAX]Model = @splat(DEFAULT),
    /// The word that is no chip, where one stands ("" in an empty file). It
    /// points into the text that was parsed.
    odd: [MAX]?[]const u8 = @splat(null),
};

pub fn parse(text: []const u8) Chips {
    var out: Chips = .{};
    const from = std.mem.trimLeft(u8, text, " \t\r\n");
    var words = std.mem.tokenizeAny(u8, from[0 .. std.mem.indexOfScalar(u8, from, '\n') orelse from.len], " \t\r");
    var word: []const u8 = "";
    for (&out.models, &out.odd) |*m, *odd| {
        word = words.next() orelse word;
        if (Model.parse(word)) |x| m.* = x else odd.* = word;
    }
    return out;
}

/// The file's text for these chips: one value when they are all alike.
pub fn format(buf: *Line, chips: []const Model) []const u8 {
    var n: usize = 0;
    for (chips[0..if (alike(chips)) 1 else chips.len], 0..) |m, i| {
        if (i > 0) {
            buf[n] = ' ';
            n += 1;
        }
        @memcpy(buf[n..][0..m.name().len], m.name());
        n += m.name().len;
    }
    buf[n] = '\n';
    return buf[0 .. n + 1];
}

pub fn alike(chips: []const Model) bool {
    return std.mem.allEqual(Model, chips, chips[0]);
}

/// Is there a chip file beside the module? A folder of that name is none.
pub fn lies(chip_path: []const u8) bool {
    return (std.fs.cwd().statFile(chip_path) catch return false).kind == .file;
}

/// What the file beside `swm_path` says; null = there is none.
pub fn read(buf: *Line, swm_path: []const u8) !?Chips {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}" ++ EXT, .{swm_path}) catch return null;
    if (!lies(path)) return null;
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    return parse(buf[0..try f.readAll(buf)]);
}

/// The file beside `swm_path`, all of it, for the save that must know whether
/// something else has changed it; null = there is none.
pub fn mark(swm_path: []const u8) ?Mark {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    return Mark.at(std.fmt.bufPrint(&pb, "{s}" ++ EXT, .{swm_path}) catch return null);
}

/// Does a save of the module at `swm_path`, whose chips are `now`, write its
/// file? One that means the same already stays as it is, whatever its spelling.
/// Where there is none, `make` allows a new one, and only a chip that is not
/// the default needs it.
pub fn due(swm_path: []const u8, now: []const Model, make: bool) bool {
    var line: Line = undefined;
    const there = (read(&line, swm_path) catch return true) orelse
        return make and !(alike(now) and now[0] == DEFAULT);
    return !std.mem.eql(Model, there.models[0..now.len], now);
}

/// ... and here it joins the save, so that both files come out or none does.
/// True = it is in it.
pub fn add(save: *Save, swm_path: []const u8, now: []const Model, make: bool) !bool {
    if (!due(swm_path, now, make)) return false;
    const path = try std.fmt.allocPrint(save.mem(), "{s}" ++ EXT, .{swm_path});
    const folder = if (std.fs.cwd().statFile(path)) |s| s.kind == .directory else |_| false;
    if (folder) { // said before a byte is written
        save.failed = std.fs.path.basename(path);
        return error.IsDir;
    }
    const line = try save.mem().create(Line);
    try save.add(path, format(line, now));
    return true;
}

// ------------------------------------------------------------------ tests

const t = std.testing;
const A: Model = .mos6581;
const B: Model = .mos8580;

test "the chip file's line: one value for all, one per chip, the last one for the rest" {
    const Case = struct { []const u8, [MAX]Model };
    for ([_]Case{
        .{ "6581\n", .{ A, A, A, A } },
        .{ "8580\n", .{ B, B, B, B } },
        .{ "6581", .{ A, A, A, A } },
        .{ "6581\r\n", .{ A, A, A, A } },
        .{ "  6581 \t 8580  \r\n", .{ A, B, B, B } },
        .{ "\n6581\n", .{ A, A, A, A } },
        .{ "8580 6581\n", .{ B, A, A, A } },
        .{ "6581 8580 6581\n", .{ A, B, A, A } },
        .{ "8580 6581 6581 8580\n", .{ B, A, A, B } },
        .{ "6581 8580 6581 8580 6581\n", .{ A, B, A, B } }, // a fifth is nobody's
        .{ "6581\n8580\n", .{ A, A, A, A } }, // one line, and no more
    }) |c| {
        const got = parse(c[0]);
        try t.expectEqualSlices(Model, &c[1], &got.models);
        for (got.odd) |o| try t.expectEqual(null, o);
    }
}

test "the chip file's line: what is no chip is an 8580, and says what stood there" {
    for ([_][]const u8{ "", "\n", "  \r\n" }) |empty| {
        const got = parse(empty);
        try t.expectEqualSlices(Model, &.{ B, B, B, B }, &got.models);
        for (got.odd) |o| try t.expectEqualStrings("", o.?);
    }
    const got = parse("6581 6582 6581\n");
    try t.expectEqualSlices(Model, &.{ A, B, A, A }, &got.models);
    try t.expectEqual(null, got.odd[0]);
    try t.expectEqualStrings("6582", got.odd[1].?);
    try t.expectEqual(null, got.odd[3]);
    // the last one holds for the rest, a wrong one too
    try t.expectEqualStrings("MOS6581", parse("8580 MOS6581").odd[3].?);
}

test "the chip file's line, written: short where it can be, and read back the same" {
    var buf: Line = undefined;
    try t.expectEqualStrings("6581\n", format(&buf, &.{A}));
    try t.expectEqualStrings("8580\n", format(&buf, &.{ B, B, B }));
    try t.expectEqualStrings("6581 8580\n", format(&buf, &.{ A, B }));
    for (1..MAX + 1) |n| for (0..@as(usize, 1) << @intCast(n)) |bits| {
        var chips: [MAX]Model = undefined;
        for (0..n) |i| chips[i] = if (bits >> @intCast(i) & 1 != 0) A else B;
        const got = parse(format(&buf, chips[0..n]));
        try t.expectEqualSlices(Model, chips[0..n], got.models[0..n]);
    };
}

test "the chip file in a save: made for a 6581, kept true, and left alone when it says the same" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const swm = try std.fs.path.join(mem, &.{ try tmp.dir.realpathAlloc(mem, "."), "x.sws" });

    const Case = struct {
        old: ?[]const u8,
        now: []const Model,
        /// what lies there afterwards: with `make`, and without
        made: ?[]const u8,
        kept: ?[]const u8,
    };
    for ([_]Case{
        .{ .old = null, .now = &.{B}, .made = null, .kept = null },
        .{ .old = null, .now = &.{ B, B }, .made = null, .kept = null },
        .{ .old = null, .now = &.{A}, .made = "6581\n", .kept = null },
        .{ .old = null, .now = &.{ B, A }, .made = "8580 6581\n", .kept = null },
        // the same meaning: not a byte moves
        .{ .old = "  6581\r\n", .now = &.{ A, A }, .made = "  6581\r\n", .kept = "  6581\r\n" },
        .{ .old = "6581 6581", .now = &.{ A, A }, .made = "6581 6581", .kept = "6581 6581" },
        .{ .old = "6581 8580 6581", .now = &.{ A, B }, .made = "6581 8580 6581", .kept = "6581 8580 6581" },
        .{ .old = "what?", .now = &.{B}, .made = "what?", .kept = "what?" },
        .{ .old = "", .now = &.{ B, B }, .made = "", .kept = "" },
        // another one: true again, in both
        .{ .old = "6581\n", .now = &.{B}, .made = "8580\n", .kept = "8580\n" },
        .{ .old = "8580", .now = &.{ A, B }, .made = "6581 8580\n", .kept = "6581 8580\n" },
        .{ .old = "what?", .now = &.{A}, .made = "6581\n", .kept = "6581\n" },
    }) |c| for ([_]bool{ true, false }) |make| {
        tmp.dir.deleteFile("x.sws.chip") catch {};
        if (c.old) |o| try tmp.dir.writeFile(.{ .sub_path = "x.sws.chip", .data = o });
        const want = if (make) c.made else c.kept;
        var save = Save.init(t.allocator);
        defer save.deinit();
        const wrote = try add(&save, swm, c.now, make);
        try save.commit();
        const got: ?[]const u8 = tmp.dir.readFileAlloc(mem, "x.sws.chip", 99) catch null;
        try t.expectEqualDeep(want, got);
        const same = if (c.old) |o| (if (want) |w| std.mem.eql(u8, o, w) else false) else want == null;
        try t.expectEqual(!same, wrote);
    };

    // a folder of that name is no file; a save that needs one says so first
    tmp.dir.deleteFile("x.sws.chip") catch {};
    try tmp.dir.makeDir("x.sws.chip");
    var line: Line = undefined;
    try t.expectEqual(null, try read(&line, swm));
    var save = Save.init(t.allocator);
    defer save.deinit();
    try t.expect(!try add(&save, swm, &.{B}, true));
    try t.expect(!try add(&save, swm, &.{A}, false));
    try t.expectError(error.IsDir, add(&save, swm, &.{A}, true));
    try t.expectEqualStrings("x.sws.chip", save.failed);
    try t.expect(!save.touched);
}
