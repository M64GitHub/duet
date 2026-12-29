//! THE NOTE AFTER A SAVE (XXXIV.2h), for a song that is one file: a SID-Wizard
//! module, or an `.it` (XXXIV.5d). And after EXPORT .SID. Three faces:
//!
//!   SAVED AS DUET       the song has become a project: its two files, and what
//!                       each one holds
//!   SAVED tune.swm      what is not in that file, and the way to keep it
//!   EXPORTED tune.sid   what is in that file, and what of the song is not
//!
//! It waits until it is read: ENTER or ESC. When it stands is main.zig's.

const std = @import("std");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const question = @import("question.zig");
const Report = @import("../sidexport.zig").Report;
const CREDIT = @import("../sidexport.zig").CREDIT;
const TextCanvas = @import("canvas.zig").TextCanvas;
const fit = question.fit;
const text = question.text;
const width = question.width;

/// Room for a name in as many cells as the box can give one.
const Fit = [4 * question.Question.NAME_W]u8;

/// A name of its own: the session's paths move on while the note stands.
const Name = struct {
    buf: Fit = undefined,
    len: usize = 0,

    fn of(name: []const u8) Name {
        var self: Name = .{};
        self.len = fit(&self.buf, name, question.Question.NAME_W).len;
        return self;
    }

    fn str(self: *const Name) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Act = enum { close, save_as_duet };

pub const Note = struct {
    face: enum { duet, left, sid },
    /// `.duet`: the project keeps an `.it`'s mixer, not a module's
    it: bool = false,
    zon: Name = .{},
    swm: Name = .{},
    /// `.duet`: the file the song was copied from; "" = it is that file still
    from: Name = .{},
    /// `.left`: what the file could not hold
    lost: Name = .{},
    /// `.sid`: `zon` is its name
    made: Report = .{},
    sel: usize = 0,

    pub fn duet(zon: []const u8, swm: []const u8, from: []const u8) Note {
        return .{
            .face = .duet,
            .it = std.ascii.endsWithIgnoreCase(swm, ".it"),
            .zon = .of(zon),
            .swm = .of(swm),
            .from = .of(from),
        };
    }

    pub fn left(swm: []const u8, lost: []const u8) Note {
        return .{ .face = .left, .swm = .of(swm), .lost = .of(lost) };
    }

    pub fn sid(name: []const u8, made: Report) Note {
        return .{ .face = .sid, .zon = .of(name), .made = made };
    }

    pub fn key(self: *Note, k: widgets.FormKey) ?Act {
        switch (k) {
            .left => self.sel = 0,
            .right => if (self.face == .left) {
                self.sel = 1;
            },
            .esc => return .close,
            .enter => return if (self.sel == 1) .save_as_duet else .close,
            else => {},
        }
        return null;
    }

    // ------------------------------------------------------------ draw

    const NOT = "NOT in the file: ";

    /// The lines of `.sid` that this song needs, in order; null = no more.
    const Said = struct {
        note: *const Note,
        i: usize = 0,
        buf: [96]u8 = undefined,

        fn next(self: *Said) ?struct { []const u8, enum { fact, left, note } } {
            const r = &self.note.made;
            while (self.i < 2 + Report.NOTES) {
                defer self.i += 1;
                switch (self.i) {
                    0 => return .{ r.facts(&self.buf), .fact },
                    1 => {
                        @memcpy(self.buf[0..NOT.len], NOT);
                        const lost = r.left(self.buf[NOT.len..]);
                        if (lost.len > 0) return .{ self.buf[0 .. NOT.len + lost.len], .left };
                    },
                    else => if (r.note(self.i - 2, &self.buf)) |s| return .{ s, .note },
                }
            }
            return null;
        }
    };

    pub fn rect(self: *const Note, cw: usize, ch: usize) question.Question.Rect {
        if (self.face == .sid) {
            var said: Said = .{ .note = self };
            var w: usize = 62;
            var h: usize = 7; // the facts and the last line, with air
            var n: usize = 0;
            while (said.next()) |line| : (n += 1) w = @max(w, line[0].len + 8);
            if (n > 1) h += n;
            return .{ .x0 = (cw -| w) / 2, .y0 = (ch -| h) / 2, .w = w, .h = h };
        }
        const w = @max(62, NOT.len + width(self.lost.str()) + 8);
        const h: usize = if (self.from.len > 0) 11 else 9;
        return .{ .x0 = (cw -| w) / 2, .y0 = (ch -| h) / 2, .w = w, .h = h };
    }

    pub fn draw(self: *const Note, c: *TextCanvas) void {
        const r = self.rect(c.w, c.h);
        const x = r.x0 + 4;
        const y = r.y0;
        var nb: Fit = undefined;
        var b: [2 * @sizeOf(Fit)]u8 = undefined;
        widgets.frame(c, r.x0, y, r.w, r.h, "");
        text(c, r.x0 + 3, y, switch (self.face) {
            .duet => " SAVED AS DUET ",
            .left => std.fmt.bufPrint(&b, " SAVED {s} ", .{fit(&nb, self.swm.str(), 40)}) catch unreachable,
            .sid => std.fmt.bufPrint(&b, " EXPORTED {s} ", .{fit(&nb, self.zon.str(), 40)}) catch unreachable,
        }, theme.text_bright, theme.header_bg);
        switch (self.face) {
            .duet => {
                const col = @min(@max(width(self.zon.str()), width(self.swm.str())) + 3, 30);
                text(c, x, y + 2, fit(&nb, self.zon.str(), col - 2), theme.text_bright, theme.bg);
                c.putStr(x + col, y + 2, if (self.it) "mixer, FX, IT CHANNELS" else "mixer, FX, PAN, QUALITY", theme.text, theme.bg);
                text(c, x, y + 3, fit(&nb, self.swm.str(), col - 2), theme.text_bright, theme.bg);
                c.putStr(x + col, y + 3, "the notes and instruments", theme.text, theme.bg);
                var at = y + 5;
                if (self.from.len > 0) {
                    text(c, x, at, std.fmt.bufPrint(&b, "{s} is a copy now.", .{
                        fit(&nb, self.swm.str(), 34),
                    }) catch unreachable, theme.text, theme.bg);
                    text(c, x, at + 1, std.fmt.bufPrint(&b, "Your {s} stays as it was.", .{
                        fit(&nb, self.from.str(), 30),
                    }) catch unreachable, theme.text, theme.bg);
                    at += 2;
                }
                c.putStr(x, at, "^S saves both from now on.", theme.accent_hot, theme.bg);
                hint(c, r, " ENTER ");
            },
            .left => {
                c.putStr(x, y + 2, NOT, theme.accent_pink, theme.bg);
                text(c, x + NOT.len, y + 2, self.lost.str(), theme.accent_pink, theme.bg);
                c.putStr(x, y + 4, "SAVE AS DUET keeps all of it.", theme.text, theme.bg);
                var bx = x;
                for ([_][]const u8{ "OK", "SAVE AS DUET" }, 0..) |l, i| {
                    const on = self.sel == i;
                    const fg = if (on) theme.bg else theme.text;
                    const bg = if (on) theme.focus_bg else theme.bg;
                    c.putRepeat(bx, y + 6, l.len + 4, ' ', fg, bg);
                    c.putStr(bx + 2, y + 6, l, fg, bg);
                    bx += l.len + 7;
                }
                hint(c, r, " LT/RT  ENTER ");
            },
            .sid => {
                var said: Said = .{ .note = self };
                var at = y + 2;
                while (said.next()) |line| {
                    text(c, x, at, line[0], switch (line[1]) {
                        .fact => theme.text_bright,
                        .left => theme.accent_pink,
                        .note => theme.text,
                    }, theme.bg);
                    at += if (line[1] == .fact) 2 else 1;
                }
                c.putStr(x, y + r.h - 3, CREDIT, theme.text_dim, theme.bg);
                hint(c, r, " ENTER ");
            },
        }
    }

    fn hint(c: *TextCanvas, r: question.Question.Rect, s: []const u8) void {
        c.putStr(r.x0 + r.w - s.len - 3, r.y0 + r.h - 1, s, theme.text_dim, theme.header_bg);
    }
};

// ---------------------------------------------------------------- tests

const t = std.testing;
const ALL = "MIXER and FX, PAN, QUALITY, EXPORT settings";

fn shown(c: *TextCanvas, n: *const Note) ![]u8 {
    c.clear();
    n.draw(c);
    return c.dumpAlloc(t.allocator);
}

test "XXXIV.2h: ENTER and ESC close the note, SAVE AS DUET has to be chosen" {
    var d = Note.duet("a.zon", "a.swm", "");
    try t.expectEqual(null, d.key(.right)); // one answer: there is nothing to choose
    try t.expectEqual(Act.close, d.key(.enter).?);
    try t.expectEqual(Act.close, d.key(.esc).?);
    var l = Note.left("a.swm", "PAN");
    try t.expectEqual(Act.close, l.key(.enter).?);
    for ("yns \t") |c| try t.expectEqual(null, l.key(.{ .char = c }));
    try t.expectEqual(null, l.key(.right));
    try t.expectEqual(null, l.key(.right));
    try t.expectEqual(Act.save_as_duet, l.key(.enter).?);
    try t.expectEqual(Act.close, l.key(.esc).?); // ... wherever the cursor is
    try t.expectEqual(null, l.key(.left));
    try t.expectEqual(Act.close, l.key(.enter).?);
}

/// All a .sid can have to say.
const EVERYTHING: Report = .{
    .sids = 4,
    .chips = .{ .mos8580, .mos6581, .mos8580, .mos6581 },
    .bytes = 20000,
    .per_tick = 2,
    .columns = true,
    .time = .{ .bpm = 136, .bpm_moves = true, .speed_moves = true, .jumps = 200 },
    .missing = .initFull(),
    .stats = .{ .dropped_tempo_fx = 200, .dropped_chip_fx = 200 },
};

test "after EXPORT .SID: what is in it, what is not, and nothing to choose" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    var n = Note.sid("a.sid", .{ .bytes = 7703 });
    try t.expectEqual(null, n.key(.right));
    try t.expectEqual(Act.close, n.key(.enter).?);
    const Say = struct { Note, []const []const u8, []const []const u8 };
    for ([_]Say{
        .{ n, &.{ " EXPORTED a.sid ", "1 SID, 8580, 7703 bytes, 50 Hz ", "Hermit's SID-Wizard.", " ENTER " }, &.{ "NOT in the file", "SAVE AS DUET" } },
        .{ .sid("b.sid", EVERYTHING), &.{
            "4 SIDs, 8580 + 6581 + 8580 + 6581, 20000 bytes, 136 BPM = 54.40 Hz x 2   │",
            "NOT in the file: SAMPLES, DUST, DUSK, PAN, MIXER and FX, SENDS ",
            "Tempo and speed change in the song: the file keeps the first ones. ",
            "200 jumps, loops or row delays of the .it: not followed. ",
            "200 note delays or tempo FX in the SID columns: left out. ",
            "200 filter FX past SID 1: left out, they would go to SID 1. ",
            "4 SIDs: WebSid's format. sidplayfp and VICE 3.9 do not open it. ",
            "Hermit's SID-Wizard.",
        }, &.{} },
    }) |say| {
        const got = try shown(&c, &say[0]);
        defer t.allocator.free(got);
        for (say[1]) |want| if (std.mem.indexOf(u8, got, want) == null) {
            std.debug.print("no \"{s}\" in:\n{s}\n", .{ want, got });
            return error.TestExpectedEqual;
        };
        for (say[2]) |not| try t.expectEqual(null, std.mem.indexOf(u8, got, not));
    }
}

test "XXXIV.2h: the words" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    const Say = struct { Note, []const []const u8, []const []const u8 };
    const copy = [_][]const u8{ "is a copy now", "stays as it was" };
    for ([_]Say{
        .{ .duet("a.zon", "a.swm", ""), &.{
            " SAVED AS DUET ",         "a.zon   mixer, FX, PAN, QUALITY", "a.swm   the notes and instruments",
            "^S saves both from now on.", " ENTER ",
        }, &copy },
        .{ .duet("b.zon", "b.sws", "a.sws"), &.{
            "b.sws   the notes", "b.sws is a copy now.", "Your a.sws stays as it was.", "^S saves both",
        }, &.{} },
        // XXXIV.5d: an `.it`'s project keeps other things
        .{ .duet("a.zon", "a.it", ""), &.{
            " SAVED AS DUET ", "a.zon   mixer, FX, IT CHANNELS", "a.it    the notes and instruments", "^S saves both",
        }, &(copy ++ [_][]const u8{ "PAN", "QUALITY" }) },
        .{ .duet("b.zon", "b.it", "a.it"), &.{ "b.it is a copy now.", "Your a.it stays as it was." }, &.{} },
        .{ .left("a.it", "MIXER and FX, IT CHANNELS, EXPORT settings"), &.{
            " SAVED a.it ", "NOT in the file: MIXER and FX, IT CHANNELS, EXPORT settings   │", "  SAVE AS DUET  ",
        }, &copy },
        .{ .left("a.swm", ALL), &.{
            " SAVED a.swm ", "NOT in the file: " ++ ALL ++ "   │", "SAVE AS DUET keeps all of it.", "  OK  ", "  SAVE AS DUET  ",
        }, &copy },
        .{ .duet("\u{e4}\u{f6}.zon", "\u{e4}\u{f6}.swm", "\u{fc}.swm"), &.{
            "\u{e4}\u{f6}.zon   mixer", "\u{e4}\u{f6}.swm is a copy now.", "Your \u{fc}.swm stays",
        }, &.{} },
        .{ .left("\u{e4}" ** 60 ++ ".swm", "PAN"), &.{" SAVED " ++ "\u{e4}" ** 27 ++ "..." ++ "\u{e4}" ** 6 ++ ".swm "}, &.{} },
    }) |say| {
        const got = try shown(&c, &say[0]);
        defer t.allocator.free(got);
        for (say[1]) |want| if (std.mem.indexOf(u8, got, want) == null) {
            std.debug.print("no \"{s}\" in:\n{s}\n", .{ want, got });
            return error.TestExpectedEqual;
        };
        for (say[2]) |not| try t.expectEqual(null, std.mem.indexOf(u8, got, not));
    }
}

test "XXXIV.2h: the note fits 80x24, whatever the files are called" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    const names = [_][]const u8{ "a.swm", "m\u{fc}ller " ** 30 ++ "end.swm", "\xff\xfe.swm", "\u{e4}" ** 80, "\u{1f3b5}" ** 60 ++ ".swm", "x" ** 255 };
    for (names) |a| for (names) |b| for ([_]Note{
        .duet(a, b, ""), .duet(a, b, a), .duet(b, a, b), .left(a, "PAN"), .left(a, ALL), .sid(a, .{}), .sid(b, EVERYTHING),
    }) |n| {
        const got = try shown(&c, &n);
        defer t.allocator.free(got);
        const r = n.rect(80, 24);
        try t.expect(r.x0 > 0 and r.x0 + r.w < 80 and r.y0 > 0 and r.y0 + r.h < 24);
        for (c.cells, 0..) |cl, i| {
            const x = i % 80;
            const y = i / 80;
            const in = x >= r.x0 and x < r.x0 + r.w and y >= r.y0 and y < r.y0 + r.h;
            if (!in) try t.expectEqual(0, cl.ch); // nothing outside it ...
            if (in and y > r.y0 and y + 1 < r.y0 + r.h and (x == r.x0 or x + 1 == r.x0 + r.w))
                try t.expectEqual('│', cl.ch); // ... or on its sides
            if (in and x + 2 == r.x0 + r.w and y > r.y0 and y + 1 < r.y0 + r.h)
                try t.expectEqual(' ', cl.ch);
        }
        try t.expectEqual('╮', c.cells[r.y0 * 80 + r.x0 + r.w - 1].ch);
    };
}
