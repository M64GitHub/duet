//! THE QUESTION BEFORE A SONG GOES AWAY (XXXIV.2d2). One popup, in front of
//! every other one:
//!
//!   REALLY QUIT?              YES / NO                     a quit, nothing unsaved
//!   UNSAVED CHANGES           SAVE / DON'T SAVE / CANCEL   a quit, a NEW, an OPEN
//!   DROP 60minuteman.swm?     YES / NO                     always: there is no ^Z for it
//!   OVERWRITE dust-cloud.it?  YES / NO                     a plain ^S over a file that
//!                                                          is not this song's, or that
//!                                                          something else has changed:
//!                                                          then one line says so
//!   WRITE INTO tune.it?       WRITE INTO IT /              SAVE AS DUET, the first time
//!                             ANOTHER NAME / CANCEL        it changes the file he opened
//!
//! It opens on the answer that keeps everything, and ESC is that answer (over
//! three answers ESC is CANCEL). `Y` and `N` answer the YES / NO ones; one with
//! three answers has no letters, so that a stray key throws nothing away.
//!
//! What an answer DOES is main.zig's (`goOn`); this file is the asking.

const std = @import("std");
const duet = @import("duet");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const swmod = duet.sid.swmod;

/// What waits for the answer.
pub const Next = union(enum) {
    quit,
    new,
    new_it,
    new_sw: usize, // how many chips
    open: []const u8, // the file
    rescue, // OPEN THE COPY, the offer's pick (XXXIV.2g)
    drop, // one half of a co-play
    save, // ^S
    save_as: []const u8, // the save dialog's pick: NO is back in the dialog
    save_into: []const u8, // ... and it is the file he opened (XXXV.2)

    pub fn dupe(self: Next, gpa: std.mem.Allocator) !Next {
        return switch (self) {
            .open => |p| .{ .open = try gpa.dupe(u8, p) },
            .save_as => |p| .{ .save_as = try gpa.dupe(u8, p) },
            .save_into => |p| .{ .save_into = try gpa.dupe(u8, p) },
            else => self,
        };
    }

    pub fn free(self: Next, gpa: std.mem.Allocator) void {
        switch (self) {
            .open, .save_as, .save_into => |p| gpa.free(p),
            else => {},
        }
    }
};

/// `other` = ANOTHER NAME.
pub const Answer = enum { yes, save, other, no };

/// Why WRITE INTO IT is asked.
pub const INTO_WHY = "You opened this file, and the save would change it.";

pub const Question = struct {
    next: Next,
    /// the song holds changes no file has: SAVE is an answer too
    unsaved: bool,
    /// the song's name, or what the YES would take; ours, like `next`
    name: []const u8,
    /// one line under the title, "" = none; ours too
    why: []const u8,
    sel: usize,
    /// a letter or ENTER waits a moment before it counts: see `typed`
    due: ?Answer = null,
    typed_at: u64,

    pub fn init(gpa: std.mem.Allocator, next: Next, unsaved: bool, name: []const u8, why: []const u8, frame: u64) !Question {
        const mine = try next.dupe(gpa);
        errdefer mine.free(gpa);
        const its_name = try gpa.dupe(u8, name);
        errdefer gpa.free(its_name);
        return .{
            .next = mine,
            .unsaved = unsaved,
            .name = its_name,
            .why = try gpa.dupe(u8, why),
            .sel = if (unsaved) 2 else 1, // (ANOTHER NAME keeps his file as well)
            // the key that asked is text as well, but only its own frame's keys
            // can have come with it
            .typed_at = frame -| 1,
        };
    }

    pub fn deinit(self: *Question, gpa: std.mem.Allocator) void {
        self.next.free(gpa);
        gpa.free(self.name);
        gpa.free(self.why);
    }

    fn labels(self: *const Question) []const []const u8 {
        if (self.next == .save_into) return &.{ "WRITE INTO IT", "ANOTHER NAME", "CANCEL" };
        return if (self.unsaved) &.{ "SAVE", "DON'T SAVE", "CANCEL" } else &.{ "YES", "NO" };
    }

    /// The answers behind the labels.
    fn answers(self: *const Question) []const Answer {
        if (self.next == .save_into) return &.{ .yes, .other, .no };
        return if (self.unsaved) &.{ .save, .yes, .no } else &.{ .yes, .no };
    }

    pub fn key(self: *Question, k: widgets.FormKey, frame: u64) ?Answer {
        switch (k) {
            .left => self.sel -|= 1,
            .right => self.sel = @min(self.sel + 1, self.labels().len - 1),
            .esc => return .no,
            .enter => self.typed(self.answers()[self.sel], frame),
            .char => |c| self.typed(if (self.labels().len > 2) null else switch (c) {
                'y', 'Y' => .yes,
                'n', 'N' => .no,
                else => null,
            }, frame),
            else => {},
        }
        return null;
    }

    /// A PASTE ANSWERS NOTHING. Text pasted into a terminal arrives as keys,
    /// all at once, and a `y` or a line end in it is no answer. So a letter or
    /// an ENTER counts when it came alone: no other text key in its frame or in
    /// the one before or after it.
    fn typed(self: *Question, a: ?Answer, frame: u64) void {
        const alone = frame > self.typed_at + 1;
        self.typed_at = frame;
        self.due = if (alone) a else null;
    }

    /// Once a frame, after its keys.
    pub fn tick(self: *const Question, frame: u64) ?Answer {
        return if (frame > self.typed_at + 1) self.due else null;
    }

    // ------------------------------------------------------------ draw

    pub const Rect = struct { x0: usize, y0: usize, w: usize, h: usize };

    /// How much of a name the widest box has room for.
    pub const NAME_W = 54;

    fn titleOf(self: *const Question, buf: *[256]u8) []const u8 {
        if (self.unsaved) return " UNSAVED CHANGES ";
        var nb: [4 * NAME_W]u8 = undefined;
        const nm = fit(&nb, self.name, NAME_W);
        return switch (self.next) {
            .drop => std.fmt.bufPrint(buf, " DROP {s}? ", .{nm}) catch " DROP? ",
            .save, .save_as => std.fmt.bufPrint(buf, " OVERWRITE {s}? ", .{nm}) catch " OVERWRITE? ",
            .save_into => std.fmt.bufPrint(buf, " WRITE INTO {s}? ", .{nm}) catch " WRITE INTO IT? ",
            else => " REALLY QUIT? ",
        };
    }

    pub fn rect(self: *const Question, cw: usize, ch: usize) Rect {
        var tb: [256]u8 = undefined;
        const least: usize = if (self.labels().len > 2) 54 else 40;
        const w: usize = if (self.unsaved) least else @max(least, width(self.titleOf(&tb)) + 6, width(self.why) + 8);
        const h: usize = if (self.unsaved) 9 else if (self.why.len > 0) 8 else 7;
        return .{ .x0 = (cw -| w) / 2, .y0 = (ch -| h) / 2, .w = w, .h = h };
    }

    pub fn draw(self: *const Question, c: *TextCanvas) void {
        const r = self.rect(c.w, c.h);
        widgets.frame(c, r.x0, r.y0, r.w, r.h, "");
        var tb: [256]u8 = undefined;
        text(c, r.x0 + 3, r.y0, self.titleOf(&tb), theme.text_bright, theme.header_bg);
        var y = r.y0 + 3;
        if (self.unsaved) {
            var nb: [4 * NAME_W]u8 = undefined;
            text(c, r.x0 + 4, y - 1, fit(&nb, self.name, r.w - 8), theme.accent_hot, theme.bg);
            var sb: [256]u8 = undefined;
            text(c, r.x0 + 4, y, self.then(&sb, r.w - 8), theme.text_dim, theme.bg);
            y += 2;
        } else if (self.why.len > 0) {
            text(c, r.x0 + 4, y - 1, self.why, theme.text, theme.bg);
            y += 1;
        }
        var total: usize = 3 * (self.labels().len - 1);
        for (self.labels()) |l| total += l.len + 4;
        var x = r.x0 + (r.w - total) / 2;
        for (self.labels(), 0..) |l, i| {
            const on = self.sel == i;
            const fg = if (on) theme.bg else theme.text;
            const bg = if (on) theme.focus_bg else theme.bg;
            c.putRepeat(x, y, l.len + 4, ' ', fg, bg);
            c.putStr(x + 2, y, l, fg, bg);
            x += l.len + 7;
        }
        const hint = if (self.labels().len > 2) " LT/RT  ENTER  ESC cancels " else " LT/RT  ENTER  Y N  ESC = NO ";
        c.putStr(r.x0 + r.w - hint.len - 3, r.y0 + r.h - 1, hint, theme.text_dim, theme.header_bg);
    }

    /// The line under the song's name: what a SAVE goes on to.
    fn then(self: *const Question, buf: *[256]u8, max: usize) []const u8 {
        var nb: [4 * NAME_W]u8 = undefined;
        return switch (self.next) {
            .new => "then NEW",
            .new_it => "then NEW IT",
            .new_sw => |chips| blk: {
                var eb: [8]u8 = undefined;
                break :blk std.fmt.bufPrint(buf, "then NEW {s}", .{
                    std.ascii.upperString(&eb, swmod.extForChips(chips)),
                }) catch "then NEW";
            },
            .open => |p| std.fmt.bufPrint(buf, "then OPEN {s}", .{
                fit(&nb, std.fs.path.basename(p), max - "then OPEN ".len),
            }) catch "then OPEN",
            .rescue => "then OPEN THE COPY",
            else => "then QUIT",
        };
    }
};

/// Why an OVERWRITE is asked: `names`, `n` files, are not what they were when
/// DUET last read or wrote them. `all` = they are every file the title names.
pub fn changedLine(buf: *[256]u8, names: []const u8, n: usize, all: bool) []const u8 {
    var nb: [4 * Question.NAME_W]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} changed on disk since you opened {s}", .{
        if (!all) fit(&nb, names, 32) else if (n == 1) "it" else "they",
        if (n == 1) "it" else "them",
    }) catch "changed on disk since you opened it";
}

/// A name in `max` cells: the middle goes when it is longer, the end — what
/// kind of file it is — stays. What is no text is shown by its bytes' count.
pub fn fit(buf: *[4 * Question.NAME_W]u8, name: []const u8, max: usize) []const u8 {
    const n = width(name);
    const cap = @min(max, Question.NAME_W);
    if (!std.unicode.utf8ValidateSlice(name)) return "a file";
    if (n <= cap) {
        @memcpy(buf[0..name.len], name);
        return buf[0..name.len];
    }
    const tail = 10;
    const head = cell(name, cap - tail - 3);
    const from = cell(name, n - tail);
    return std.fmt.bufPrint(buf, "{s}...{s}", .{ name[0..head], name[from..] }) catch "a file";
}

/// Cells a text takes: one a character.
pub fn width(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Where the `n`th character begins.
fn cell(s: []const u8, n: usize) usize {
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    for (0..n) |_| _ = it.nextCodepointSlice() orelse break;
    return it.i;
}

/// `putStr` writes bytes; a file's name can be more than ASCII.
pub fn text(c: *TextCanvas, x: usize, y: usize, s: []const u8, fg: theme.Rgb, bg: theme.Rgb) void {
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    var i: usize = 0;
    while (it.nextCodepoint()) |cp| : (i += 1) c.put(x + i, y, if (cp < ' ') '?' else cp, fg, bg);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn ask(next: Next, unsaved: bool, name: []const u8) !Question {
    return Question.init(t.allocator, next, unsaved, name, "", 100);
}

/// One key alone, and the frames after it.
fn press(q: *Question, k: widgets.FormKey, frame: u64) ?Answer {
    return q.key(k, frame) orelse q.tick(frame) orelse q.tick(frame + 1) orelse q.tick(frame + 2);
}

test "XXXIV.2d2: a question opens on the answer that keeps everything, ESC is that answer" {
    for ([_]bool{ false, true }) |unsaved| {
        var q = try ask(.quit, unsaved, "a.it");
        defer q.deinit(t.allocator);
        try t.expectEqual(.no, press(&q, .enter, 200).?);
        try t.expectEqual(.no, q.key(.esc, 200).?);
        q.sel = 0;
        try t.expectEqual(.no, q.key(.esc, 200).?);
        // the cursor stops at both ends
        for (0..5) |_| try t.expectEqual(null, q.key(.right, 210));
        try t.expectEqual(.no, press(&q, .enter, 220).?);
        for (0..5) |_| try t.expectEqual(null, q.key(.left, 230));
        try t.expectEqual(if (unsaved) Answer.save else .yes, press(&q, .enter, 240).?);
        _ = q.key(.right, 250);
        try t.expectEqual(if (unsaved) Answer.yes else .no, press(&q, .enter, 260).?);
    }
}

test "XXXIV.2d2: Y and N answer a YES / NO, no letter answers UNSAVED CHANGES" {
    for ([_]Next{ .quit, .drop, .save }) |next| {
        var q = try ask(next, false, "a.it");
        defer q.deinit(t.allocator);
        for ("yY", "nN", 0..) |y, n, i| {
            try t.expectEqual(.yes, press(&q, .{ .char = y }, 200 + 20 * i).?);
            try t.expectEqual(.no, press(&q, .{ .char = n }, 210 + 20 * i).?);
        }
    }
    var q = try ask(.quit, true, "a.it");
    defer q.deinit(t.allocator);
    for (0x20..0x7f) |c| {
        q.sel = 0;
        try t.expectEqual(null, press(&q, .{ .char = @intCast(c) }, 200 + 10 * c));
    }
}

test "XXXV.2: WRITE INTO IT opens on ANOTHER NAME, ESC cancels, no letter answers" {
    var q = try Question.init(t.allocator, .{ .save_into = "/x/tune.zon" }, false, "tune.it", INTO_WHY, 100);
    defer q.deinit(t.allocator);
    try t.expectEqual(.other, press(&q, .enter, 200).?);
    try t.expectEqual(.no, q.key(.esc, 210).?);
    _ = q.key(.right, 220);
    try t.expectEqual(.no, press(&q, .enter, 230).?);
    for (0..3) |_| _ = q.key(.left, 240);
    try t.expectEqual(.yes, press(&q, .enter, 250).?);
    for (0x20..0x7f) |c| try t.expectEqual(null, press(&q, .{ .char = @intCast(c) }, 300 + 10 * c));

    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    q.draw(&c);
    const shown = try c.dumpAlloc(t.allocator);
    defer t.allocator.free(shown);
    var at: usize = 0;
    for ([_][]const u8{ " WRITE INTO tune.it? ", INTO_WHY, "WRITE INTO IT", "ANOTHER NAME", "CANCEL", "ESC cancels" }) |want|
        at = std.mem.indexOfPos(u8, shown, at, want) orelse return error.TestExpectedEqual;
}

test "XXXIV.2d2: a paste answers nothing" {
    for ([_]bool{ false, true }) |unsaved| {
        var q = try ask(.quit, unsaved, "a.it");
        defer q.deinit(t.allocator);
        try t.expectEqual(.no, press(&q, .enter, 101).?); // as soon as it is seen
        q.due = null;
        q.sel = 0;
        // all in one frame, over two, and one key a frame; and one that starts
        // with the very key that opened the question (frame 100)
        for ([_][]const u8{ "yes\ry", "y\r", "\r\r", "ny" }) |paste| for ([_]u64{ 0, 2, 1 }) |per| {
            for ([_]u64{ 100, 300 }) |at| {
                var f = at;
                q.typed_at = 99;
                for (paste, 0..) |c, i| {
                    f = at + if (per == 0) 0 else i / per;
                    const k: widgets.FormKey = if (c == '\r') .enter else .{ .char = c };
                    try t.expectEqual(null, q.key(k, f));
                    // the frame's end, while more of it is on its way
                    if (i + 1 < paste.len) try t.expectEqual(null, q.tick(f));
                }
                for (f..f + 5) |g| try t.expectEqual(null, q.tick(g));
            }
        };
    }
}

test "XXXIV.2d2: it fits 80x24, whatever the file is called" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    const long = "m\u{fc}ller " ** 30 ++ "end.swm";
    const names = [_][]const u8{ "60minuteman.swm", "SWM", "", long, "\xff\xfe.it", "\u{e4}" ** 60 };
    for ([_]Next{ .quit, .new, .new_it, .{ .new_sw = 4 }, .{ .open = "/a/" ++ long }, .drop, .save, .{ .save_as = "/a/" ++ long }, .{ .save_into = "/a/" ++ long } }) |next| {
        for (names) |name| for ([_]bool{ false, true }) |unsaved| {
            var q = try ask(next, unsaved, name);
            defer q.deinit(t.allocator);
            c.clear();
            q.draw(&c);
            const r = q.rect(80, 24);
            try t.expect(r.x0 > 0 and r.x0 + r.w < 80 and r.y0 > 0 and r.y0 + r.h < 24);
            // nothing stands on the border or outside it
            for (c.cells, 0..) |cl, i| {
                const x = i % 80;
                const y = i / 80;
                if (x < r.x0 or x >= r.x0 + r.w or y < r.y0 or y >= r.y0 + r.h)
                    try t.expectEqual(0, cl.ch);
            }
            for (r.y0 + 1..r.y0 + r.h - 1) |y| {
                try t.expectEqual('│', c.cells[y * 80 + r.x0].ch);
                try t.expectEqual('│', c.cells[y * 80 + r.x0 + r.w - 1].ch);
            }
            try t.expectEqual('╮', c.cells[r.y0 * 80 + r.x0 + r.w - 1].ch);
        };
    }
    // ... and with the longest reason there is
    for (names) |name| for ([_]usize{ 1, 3 }) |n| for ([_]bool{ false, true }) |all| {
        var wb: [256]u8 = undefined;
        var q = try Question.init(t.allocator, .save, false, name, changedLine(&wb, name, n, all), 100);
        defer q.deinit(t.allocator);
        c.clear();
        q.draw(&c);
        const r = q.rect(80, 24);
        try t.expect(r.x0 > 0 and r.x0 + r.w < 80);
        try t.expect(width(q.why) + 8 <= r.w);
        for (r.y0 + 1..r.y0 + r.h - 1) |y|
            try t.expectEqual('│', c.cells[y * 80 + r.x0 + r.w - 1].ch);
    };
}

test "XXXIV.2f: the reason says which files changed, and that it is one or more" {
    var b: [256]u8 = undefined;
    try t.expectEqualStrings("it changed on disk since you opened it", changedLine(&b, "a.swm", 1, true));
    try t.expectEqualStrings("they changed on disk since you opened them", changedLine(&b, "p.it + p.swm", 2, true));
    // another song's file is in the title too: name the one that changed
    try t.expectEqualStrings("p.swm changed on disk since you opened it", changedLine(&b, "p.swm", 1, false));
    try t.expectEqualStrings("p.zon + p.swm changed on disk since you opened them", changedLine(&b, "p.zon + p.swm", 2, false));

    // the title, the reason, the answers: a row each, and NO is selected
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    var q = try Question.init(t.allocator, .save, false, "a.swm", changedLine(&b, "a.swm", 1, true), 100);
    defer q.deinit(t.allocator);
    q.draw(&c);
    const shown = try c.dumpAlloc(t.allocator);
    defer t.allocator.free(shown);
    var at: usize = 0;
    for ([_][]const u8{ " OVERWRITE a.swm? ", "it changed on disk since you opened it", "YES", "NO" }) |want|
        at = std.mem.indexOfPos(u8, shown, at, want) orelse return error.TestExpectedEqual;
    try t.expectEqual(.no, press(&q, .enter, 200).?);
}

test "XXXIV.2d2: the words" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    const Say = struct { Next, bool, []const u8, []const []const u8 };
    const long = "a-very-long-name-for-a-song-that-nobody-would-ever-type-" ** 2 ++ ".it";
    for ([_]Say{
        .{ .quit, false, "a.it", &.{ " REALLY QUIT? ", "YES", "NO" } },
        .{ .quit, true, "a.it", &.{ " UNSAVED CHANGES ", "a.it", "then QUIT", "SAVE", "DON'T SAVE", "CANCEL" } },
        .{ .new, true, "a.it", &.{"then NEW "} },
        .{ .new_it, true, "a.it", &.{"then NEW IT"} },
        .{ .{ .new_sw = 2 }, true, "a.it", &.{"then NEW .SWS"} },
        .{ .{ .open = "/x/y/b.zon" }, true, "a.it", &.{"then OPEN b.zon"} },
        .{ .rescue, true, "a.it", &.{"then OPEN THE COPY"} },
        .{ .drop, false, "60minuteman.swm", &.{ " DROP 60minuteman.swm? ", "YES", "NO" } },
        .{ .save, false, "\u{fc}ber.it", &.{" OVERWRITE \u{fc}ber.it? "} },
        .{ .{ .save_as = "/x/ninfa.zon" }, false, "ninfa.swm", &.{ " OVERWRITE ninfa.swm? ", "YES", "NO" } },
        .{ .save, false, long, &.{ " OVERWRITE a-very-long-name", "...r-type-.it? " } },
    }) |say| {
        var q = try ask(say[0], say[1], say[2]);
        defer q.deinit(t.allocator);
        c.clear();
        q.draw(&c);
        const shown = try c.dumpAlloc(t.allocator);
        defer t.allocator.free(shown);
        for (say[3]) |want| if (std.mem.indexOf(u8, shown, want) == null) {
            std.debug.print("no \"{s}\" in:\n{s}\n", .{ want, shown });
            return error.TestExpectedEqual;
        };
    }
}
