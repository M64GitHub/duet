//! MOVE TO ... (XXXIV.4): an instrument gets another number, and what stands
//! there takes its place. One popup:
//!
//!   MOVE I03 pad
//!   TO  05   I05 kick - they swap places
//!   [ ] UPDATE PATTERNS        off: the notes keep their numbers
//!   12 notes in 3 patterns say I05: they play pad then
//!
//! The patterns name every list but one: a P## in a song with instruments is
//! named by its I## and K## only, and those follow by themselves.
//!
//! What it does to the song is `stepland.moveSlot`; main.zig finds out what
//! stands where (`Look`).

const std = @import("std");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const question = @import("question.zig");
const stepland = @import("../stepland.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const Act = enum { close, move };

const Text = [160]u8;

/// A name in `max` cells. Its bytes go on the screen as the list puts them
/// there: an old module's need not be UTF-8.
const Fit = [32]u8;

pub fn fit(buf: *Fit, name: []const u8, max: usize) []const u8 {
    if (name.len <= max) return name;
    return std.fmt.bufPrint(buf, "{s}...", .{name[0 .. max - 3]}) catch name[0..max];
}

pub const Move = struct {
    letter: u8,
    /// Both as the lists show them, from 1.
    from: u8,
    to: u8,
    last: u8,
    /// The next digit starts a new number.
    fresh: bool = true,
    patterns: bool = false,
    in_patterns: bool,
    /// The number `look` speaks of; 0 = none yet.
    looked: u8 = 0,
    look: Look = .{},
    /// An ENTER waits a moment before it counts: see `typed`.
    due: bool = false,
    typed_at: u64,

    pub const Look = struct {
        name: []const u8 = "",
        there: []const u8 = "",
        there_blank: bool = false,
        out: stepland.Notes = .{}, // the notes that name `from`
        in: stepland.Notes = .{}, // ... and `to`
        follow: stepland.Follow = .{},
    };

    /// `frame` = the one of the ENTER that opened it.
    pub fn init(letter: u8, at: u8, last: u8, in_patterns: bool, frame: u64) Move {
        return .{ .letter = letter, .from = at, .to = at, .last = last, .in_patterns = in_patterns, .typed_at = frame };
    }

    pub fn ok(self: *const Move) bool {
        return self.to >= 1 and self.to <= self.last and self.to != self.from;
    }

    pub fn key(self: *Move, k: widgets.FormKey, frame: u64) ?Act {
        switch (k) {
            .esc => return .close,
            .up => self.walk(-1),
            .down => self.walk(1),
            // the list's own direction: up is a lower number
            .adjust => |d| self.walk(if (d == 10) -16 else if (d == -10) 16 else d),
            .enter => self.typed(true, frame),
            .backspace => {
                self.to >>= 4;
                self.fresh = false;
                self.typed(false, frame);
            },
            .char => |c| {
                self.typed(false, frame);
                if (c == ' ') {
                    if (self.in_patterns) self.patterns = !self.patterns;
                } else if (std.fmt.charToDigit(c, 16)) |d| {
                    self.to = if (self.fresh) d else self.to << 4 | d;
                    self.fresh = false;
                } else |_| {}
            },
            else => {},
        }
        return null;
    }

    fn walk(self: *Move, d: i16) void {
        self.to = @intCast(std.math.clamp(@as(i16, self.to) + d, 1, self.last));
        self.fresh = true;
        self.due = false; // the ENTER before it meant another number
    }

    /// A PASTE ANSWERS NOTHING, by the question's own rule: an ENTER counts when
    /// no other text key came in its frame or in the one before or after it.
    fn typed(self: *Move, enter: bool, frame: u64) void {
        self.due = enter and frame > self.typed_at + 1;
        self.typed_at = frame;
    }

    /// Once a frame, after its keys, while nothing stands in front of it.
    pub fn tick(self: *Move, frame: u64) ?Act {
        if (!self.due or frame <= self.typed_at + 1) return null;
        self.due = false;
        // a question came up in between: that ENTER is long forgotten
        return if (frame == self.typed_at + 2 and self.ok()) .move else null;
    }

    // ------------------------------------------------------------ draw

    const W = 76;

    pub fn rect(_: *const Move, cw: usize, ch: usize) question.Question.Rect {
        const h: usize = 10;
        return .{ .x0 = (cw -| W) / 2, .y0 = (ch -| h) / 2, .w = W, .h = h };
    }

    pub fn draw(self: *const Move, c: *TextCanvas) void {
        const r = self.rect(c.w, c.h);
        const x = r.x0 + 4;
        var b: Text = undefined;
        var nb: Fit = undefined;
        widgets.frame(c, r.x0, r.y0, r.w, r.h, "");
        c.putStr(r.x0 + 3, r.y0, std.fmt.bufPrint(&b, " MOVE {c}{X:0>2} {s}{s}", .{
            self.letter, self.from, fit(&nb, self.look.name, 26), @as([]const u8, if (self.look.name.len > 0) " " else ""),
        }) catch " MOVE ", theme.text_bright, theme.header_bg);
        c.putStr(x, r.y0 + 2, "TO", theme.text, theme.bg);
        var t: [2]u8 = undefined;
        widgets.valueChip(c, x + 4, r.y0 + 2, 4, std.fmt.bufPrint(&t, "{X:0>2}", .{self.to}) catch "", true, true);
        c.putStr(x + 11, r.y0 + 2, self.target(&b), if (self.ok()) theme.accent_hot else theme.text_dim, theme.bg);
        var y = r.y0 + 4;
        if (self.in_patterns) {
            c.putStr(x, y, if (self.patterns) "[x] UPDATE PATTERNS" else "[ ] UPDATE PATTERNS", if (self.patterns) theme.text_bright else theme.text, theme.bg);
            for (0..2) |i| {
                y += 1;
                c.putStr(x, y, self.notes(&b, i), theme.text_dim, theme.bg);
            }
            y += 1;
        } else {
            c.putStr(x, y, "What plays it goes with it:", theme.text, theme.bg);
            y += 1;
        }
        c.putStr(x, y, self.follows(&b), theme.text_dim, theme.bg);
        const hint = if (self.in_patterns) " 0-F  UP/DN  SPACE = PATTERNS  ENTER  ESC " else " 0-F  UP/DN  ENTER  ESC ";
        c.putStr(r.x0 + r.w - hint.len - 3, r.y0 + r.h - 1, hint, theme.text_dim, theme.header_bg);
    }

    fn synth(self: *const Move) bool {
        return self.letter == 'D' or self.letter == 'K';
    }

    /// Who stands at the number that is typed.
    pub fn target(self: *const Move, b: *Text) []const u8 {
        var nb: Fit = undefined;
        if (self.to == self.from) return "its number now: type another one, or UP/DN";
        if (!self.ok()) return std.fmt.bufPrint(b, "no such slot: 01 to {X:0>2}", .{self.last}) catch "";
        if (self.look.there_blank) return std.fmt.bufPrint(b, "{c}{X:0>2} is {s}", .{
            self.letter, self.to, @as([]const u8, if (self.synth()) "free: the default patch" else "empty"),
        }) catch "";
        return std.fmt.bufPrint(b, "{c}{X:0>2}{s}{s} - they swap places", .{
            self.letter, self.to, @as([]const u8, if (self.look.there.len > 0) " " else ""), fit(&nb, self.look.there, 26),
        }) catch "";
    }

    /// What it means for the notes, in one line or two: `22 notes in 5
    /// patterns`, because that is how he reads a song.
    pub fn notes(self: *const Move, b: *Text, line: usize) []const u8 {
        const out = self.look.out;
        const in = self.look.in;
        if (!self.ok()) return "";
        if (out.n + in.n == 0) return if (line == 0) "no note names one of the two" else "";
        if (self.patterns) {
            if (line > 0) return "";
            if (in.n == 0) return std.fmt.bufPrint(b, "{d} note{s} in {d} pattern{s} go{s} with it", .{ out.n, s(out.n), out.patterns, s(out.patterns), es(out.n) }) catch "";
            if (out.n == 0) return std.fmt.bufPrint(b, "{d} note{s} in {d} pattern{s} come{s} the other way", .{ in.n, s(in.n), in.patterns, s(in.patterns), v(in.n) }) catch "";
            return std.fmt.bufPrint(b, "{d} note{s} in {d} pattern{s} go{s} with it, {d} in {d} come{s} the other way", .{
                out.n, s(out.n), out.patterns, s(out.patterns), es(out.n), in.n, in.patterns, v(in.n),
            }) catch "";
        }
        // the notes keep their numbers: first those that get THIS sound
        const mine = line == 0 and in.n > 0;
        if (!mine and (out.n == 0 or (line == 1) != (in.n > 0))) return "";
        const n = if (mine) in else out;
        var nb: Fit = undefined;
        const plays: []const u8 = if (mine)
            (if (self.look.name.len > 0) fit(&nb, self.look.name, 16) else "this one")
        else if (self.look.there_blank)
            (if (self.synth()) "the default patch" else "an empty slot")
        else if (self.look.there.len > 0) fit(&nb, self.look.there, 16) else "the other one";
        return std.fmt.bufPrint(b, "{d} note{s} in {d} pattern{s} say{s} {c}{X:0>2}: {s} {s} then", .{
            n.n,                              s(n.n),                                                     n.patterns, s(n.patterns), v(n.n), self.letter,
            if (mine) self.to else self.from, @as([]const u8, if (n.n == 1) "it plays" else "they play"), plays,
        }) catch "";
    }

    /// What names one of the two inside the song, and follows by itself.
    pub fn follows(self: *const Move, b: *Text) []const u8 {
        const f = self.look.follow;
        if (!self.ok()) return "";
        if (self.synth()) return if (f.slots == 0) "" else std.fmt.bufPrint(b, "{d} {s} slot{s} follow{s}", .{
            f.slots, @as([]const u8, if (self.letter == 'D') "DUST" else "DUSK"), s(f.slots), v(f.slots),
        }) catch "";
        if (f.ins + f.dusk == 0) return if (self.in_patterns) "" else "no I## or K## plays one of the two";
        return if (f.dusk == 0)
            std.fmt.bufPrint(b, "{d} I## follow{s}", .{ f.ins, v(f.ins) }) catch ""
        else if (f.ins == 0)
            std.fmt.bufPrint(b, "{d} K## follow{s}", .{ f.dusk, v(f.dusk) }) catch ""
        else
            std.fmt.bufPrint(b, "{d} I## and {d} K## follow", .{ f.ins, f.dusk }) catch "";
    }
};

/// One of something is not "1 notes".
fn s(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}
fn es(n: usize) []const u8 {
    return if (n == 1) "es" else "";
}
fn v(n: usize) []const u8 {
    return if (n == 1) "s" else "";
}

// ---------------------------------------------------------------- tests

const tt = std.testing;

fn moveAt(at: u8, last: u8) Move {
    return Move.init('I', at, last, true, 100);
}

/// Keys that came alone, 10 frames apart.
fn press(m: *Move, keys: []const widgets.FormKey, frame: *u64) ?Act {
    for (keys) |k| {
        frame.* += 10;
        if (m.key(k, frame.*) orelse m.tick(frame.* + 1) orelse m.tick(frame.* + 2)) |a| return a;
    }
    return null;
}

test "XXXIV.4: the number is hex, UP and DOWN walk it, it stops at the list's ends" {
    var f: u64 = 200;
    var m = moveAt(3, 0x24);
    try tt.expectEqual(@as(u8, 3), m.to);
    const Case = struct { []const widgets.FormKey, u8 };
    for ([_]Case{
        .{ &.{.{ .char = '1' }}, 0x01 },
        .{ &.{.{ .char = 'a' }}, 0x1A }, // the second digit
        .{ &.{.{ .char = '4' }}, 0xA4 }, // a third: the first one goes
        .{ &.{.down}, 0x24 }, // past the end: back to the last
        .{ &.{.down}, 0x24 },
        .{ &.{.up}, 0x23 },
        .{ &.{.{ .char = '2' }}, 0x02 }, // after a walk a digit starts again
        .{ &.{ .up, .up, .up }, 0x01 },
        .{ &.{.{ .adjust = -10 }}, 0x11 },
        .{ &.{.{ .adjust = 1 }}, 0x12 },
        .{ &.{.{ .adjust = 10 }}, 0x02 },
        .{ &.{ .{ .char = '1' }, .{ .char = 'F' }, .backspace }, 0x01 },
        .{ &.{.{ .char = 'z' }}, 0x01 }, // no digit
    }) |c| {
        try tt.expectEqual(null, press(&m, c[0], &f));
        try tt.expectEqual(c[1], m.to);
    }
}

test "XXXIV.4: ENTER moves, but not to its own number and not past the end; ESC closes" {
    var f: u64 = 200;
    var m = moveAt(3, 0x1D);
    try tt.expectEqual(null, press(&m, &.{.enter}, &f)); // its own
    for ([_]struct { u8, bool }{ .{ 0, false }, .{ 1, true }, .{ 3, false }, .{ 0x1D, true }, .{ 0x1E, false }, .{ 0xFF, false } }) |c| {
        m.to = c[0];
        try tt.expectEqual(@as(?Act, if (c[1]) .move else null), press(&m, &.{.enter}, &f));
    }
    try tt.expectEqual(Act.close, press(&m, &.{.esc}, &f).?);
    // SPACE is the checkbox, off at the start; where the patterns name nothing it is no key
    try tt.expect(!m.patterns);
    _ = press(&m, &.{.{ .char = ' ' }}, &f);
    try tt.expect(m.patterns);
    var p = Move.init('P', 1, 0xFF, false, 0);
    _ = press(&p, &.{.{ .char = ' ' }}, &f);
    try tt.expect(!p.patterns);
}

test "XXXIV.4: a paste answers nothing" {
    // all in one frame, over two, and one key a frame; and one that comes with
    // the very ENTER that opened the popup (frame 100)
    for ([_][]const u8{ "05\r", "5\r\r", "\r5", "5 \r7", "\x085\r" }) |paste| for ([_]u64{ 0, 2, 1 }) |per| {
        for ([_]u64{ 100, 300 }) |at| {
            var m = moveAt(3, 0x24);
            m.to = 7; // an ENTER alone would move
            var f = at;
            for (paste, 0..) |c, i| {
                f = at + if (per == 0) 0 else i / per;
                const k: widgets.FormKey = switch (c) {
                    '\r' => .enter,
                    8 => .backspace,
                    else => .{ .char = c },
                };
                try tt.expectEqual(null, m.key(k, f));
                if (i + 1 < paste.len) try tt.expectEqual(null, m.tick(f));
            }
            for (f..f + 5) |g| try tt.expectEqual(null, m.tick(g));
        }
    };
    // an ENTER that a question covered is forgotten
    var m = moveAt(3, 0x24);
    m.to = 7;
    _ = m.key(.enter, 200);
    try tt.expectEqual(null, m.tick(260));
    _ = m.key(.enter, 300);
    try tt.expectEqual(Act.move, m.tick(302).?);
}

test "XXXIV.4: it says who stands there, notes and patterns, and one of something is one" {
    var b: Text = undefined;
    var m = moveAt(3, 0x24);
    m.look.name = "pad";
    try tt.expectEqualStrings("its number now: type another one, or UP/DN", m.target(&b));
    try tt.expectEqualStrings("", m.notes(&b, 0));
    m.to = 0x25;
    try tt.expectEqualStrings("no such slot: 01 to 24", m.target(&b));
    m.to = 5;
    m.look.there = "kick";
    try tt.expectEqualStrings("I05 kick - they swap places", m.target(&b));
    m.look.there = "";
    try tt.expectEqualStrings("I05 - they swap places", m.target(&b));
    m.look.there = "kick";
    try tt.expectEqualStrings("no note names one of the two", m.notes(&b, 0));
    m.look.out = .{ .n = 22, .patterns = 5 };
    m.look.in = .{ .n = 12, .patterns = 3 };
    try tt.expectEqualStrings("12 notes in 3 patterns say I05: they play pad then", m.notes(&b, 0));
    try tt.expectEqualStrings("22 notes in 5 patterns say I03: they play kick then", m.notes(&b, 1));
    m.patterns = true;
    try tt.expectEqualStrings("22 notes in 5 patterns go with it, 12 in 3 come the other way", m.notes(&b, 0));
    try tt.expectEqualStrings("", m.notes(&b, 1));
    m.look.out = .{ .n = 1, .patterns = 1 };
    m.look.in = .{ .n = 1, .patterns = 1 };
    try tt.expectEqualStrings("1 note in 1 pattern goes with it, 1 in 1 comes the other way", m.notes(&b, 0));
    m.look.out = .{};
    try tt.expectEqualStrings("1 note in 1 pattern comes the other way", m.notes(&b, 0));
    m.patterns = false;
    try tt.expectEqualStrings("1 note in 1 pattern says I05: it plays pad then", m.notes(&b, 0));
    try tt.expectEqualStrings("", m.notes(&b, 1));
    m.look.in = .{};
    m.look.out = .{ .n = 2, .patterns = 1 };
    m.look.there_blank = true;
    try tt.expectEqualStrings("I05 is empty", m.target(&b));
    try tt.expectEqualStrings("2 notes in 1 pattern say I03: they play an empty slot then", m.notes(&b, 0));
    m.patterns = true;
    try tt.expectEqualStrings("2 notes in 1 pattern go with it", m.notes(&b, 0));
    try tt.expectEqualStrings("", m.follows(&b));

    var p = Move.init('P', 1, 0xFF, false, 0);
    p.to = 2;
    try tt.expectEqualStrings("no I## or K## plays one of the two", p.follows(&b));
    p.look.follow = .{ .ins = 1 };
    try tt.expectEqualStrings("1 I## follows", p.follows(&b));
    p.look.follow = .{ .ins = 2, .dusk = 1 };
    try tt.expectEqualStrings("2 I## and 1 K## follow", p.follows(&b));
    p.look.follow = .{ .dusk = 2 };
    try tt.expectEqualStrings("2 K## follow", p.follows(&b));
    var d = Move.init('D', 1, 32, true, 0);
    d.to = 9;
    d.look.there_blank = true;
    d.look.follow = .{ .slots = 1 };
    try tt.expectEqualStrings("D09 is free: the default patch", d.target(&b));
    try tt.expectEqualStrings("1 DUST slot follows", d.follows(&b));
}

test "XXXIV.4: it fits 80x24, whatever the two are called" {
    var c = try TextCanvas.init(tt.allocator, 80, 24);
    defer c.deinit();
    const long = "m\xfcller " ** 30;
    for ([_][]const u8{ "", "pad", long, "\xff\xfe" }) |name| for ([_]bool{ false, true }) |patterns| for ([_]bool{ false, true }) |in_patterns| {
        var m = Move.init('W', 3, 0x24, in_patterns, 0);
        m.to = 5;
        m.patterns = patterns;
        m.look = .{ .name = name, .there = name, .out = .{ .n = 9999, .patterns = 200 }, .in = .{ .n = 9999, .patterns = 200 }, .follow = .{ .ins = 255, .dusk = 32 } };
        c.clear();
        m.draw(&c);
        const r = m.rect(80, 24);
        try tt.expect(r.x0 + r.w <= 80 and r.y0 + r.h <= 24);
        var b: Text = undefined;
        for ([_][]const u8{ m.target(&b), m.follows(&b), m.notes(&b, 0), m.notes(&b, 1) }, [_]usize{ 11, 0, 0, 0 }) |line, in|
            try tt.expect(line.len + in <= r.w - 6);
    };
}
