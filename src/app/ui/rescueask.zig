//! THE OFFER (XXXIV.2g): a DUET ended with unsaved work, and its copy is there
//! (../rescue.zig). At a start, in front of the page:
//!
//!   DUET ENDED WITH UNSAVED WORK    OPEN THE COPY / NOT NOW / THROW AWAY
//!   THROW AWAY 60minuteman.swm?     YES / NO      there is no ^Z for it
//!
//! It opens on OPEN THE COPY: that loses nothing. ESC is NOT NOW, and NOT NOW
//! asks again at the next start. Several copies are a list, newest first.
//!
//! What an answer DOES is main.zig's.

const std = @import("std");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const question = @import("question.zig");
const rescue = @import("../rescue.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const Act = enum { open, later, away };

/// How many rows the list has at most: it fits 80x24, and scrolls.
const ROWS = 8;
const NAME_W = 34;

pub const Offer = struct {
    gpa: std.mem.Allocator,
    /// at least one; ours, and each one's lock with it
    found: []rescue.Found,
    n: usize,
    at: usize = 0,
    sel: usize = 0,
    /// THROW AWAY was chosen, and asks
    sure: bool = false,
    /// ENTER waits a moment before it counts: see `question.typed`
    due: ?struct { do: Do, at: usize } = null,
    /// the frame of the last text key; null = there was none yet
    typed_at: ?u64 = null,

    const Do = enum { open, later, away, sure, back };

    pub fn init(gpa: std.mem.Allocator, found: []rescue.Found) ?Offer {
        if (found.len == 0) return null;
        return .{ .gpa = gpa, .found = found, .n = found.len };
    }

    /// Whatever is still in the list stays on the disk, for the next start.
    pub fn deinit(self: *Offer) void {
        for (self.found[0..self.n]) |*f| f.letGo();
        self.gpa.free(self.found);
    }

    pub fn key(self: *Offer, k: widgets.FormKey, frame: u64) ?Act {
        const last: usize = if (self.sure) 1 else 2;
        switch (k) {
            .up => if (!self.sure) {
                self.at -|= 1;
            },
            .down => if (!self.sure) {
                self.at = @min(self.at + 1, self.n - 1);
            },
            .left => self.sel -|= 1,
            .right => self.sel = @min(self.sel + 1, last),
            .esc => return self.run(if (self.sure) .back else .later),
            .enter => self.typed(if (self.sure)
                (if (self.sel == 0) .away else .back)
            else switch (self.sel) {
                0 => .open,
                1 => .later,
                else => .sure,
            }, frame),
            .char => self.typed(null, frame),
            else => {},
        }
        return null;
    }

    /// A PASTE ANSWERS NOTHING, by the question's own rule: an ENTER counts when
    /// no other text key came in its frame or in the one before or after it.
    fn typed(self: *Offer, do: ?Do, frame: u64) void {
        const alone = if (self.typed_at) |at| frame > at + 1 else true;
        self.typed_at = frame;
        self.due = if (do != null and alone) .{ .do = do.?, .at = self.at } else null;
    }

    /// Once a frame, after its keys, while nothing stands in front of it.
    pub fn tick(self: *Offer, frame: u64) ?Act {
        const due = self.due orelse return null;
        if (frame <= self.typed_at.? + 1) return null;
        self.due = null;
        // a question came up in between: that ENTER is long forgotten
        if (frame > self.typed_at.? + 2) return null;
        self.at = due.at;
        return self.run(due.do);
    }

    fn run(self: *Offer, do: Do) ?Act {
        self.due = null;
        self.sure = do == .sure;
        self.sel = if (self.sure) 1 else 0;
        return switch (do) {
            .open => .open,
            .later => .later,
            .away => .away,
            .sure, .back => null,
        };
    }

    /// The copy the cursor is on.
    pub fn here(self: *const Offer) *const rescue.Found {
        return &self.found[self.at];
    }

    /// ... leaves the list: it is the caller's now.
    pub fn take(self: *Offer) rescue.Found {
        const f = self.found[self.at];
        std.mem.copyForwards(rescue.Found, self.found[self.at .. self.n - 1], self.found[self.at + 1 .. self.n]);
        self.n -= 1;
        self.at = @min(self.at, self.n -| 1);
        return f;
    }

    // ------------------------------------------------------------ draw

    fn nameOf(f: *const rescue.Found) []const u8 {
        return if (f.origin.path()) |p| std.fs.path.basename(p) else "a new song, never saved";
    }

    fn rows(self: *const Offer) usize {
        return @min(self.n, ROWS);
    }

    pub fn rect(self: *const Offer, cw: usize, ch: usize) question.Question.Rect {
        const w: usize = 62;
        const h: usize = if (self.sure) 7 else 9 + self.rows();
        return .{ .x0 = (cw -| w) / 2, .y0 = (ch -| h) / 2, .w = w, .h = h };
    }

    pub fn draw(self: *const Offer, c: *TextCanvas) void {
        const r = self.rect(c.w, c.h);
        const x = r.x0 + 4;
        var nb: [4 * question.Question.NAME_W]u8 = undefined;
        var b: [256]u8 = undefined;
        widgets.frame(c, r.x0, r.y0, r.w, r.h, "");
        if (self.sure) {
            const nm = question.fit(&nb, nameOf(self.here()), NAME_W);
            question.text(c, r.x0 + 3, r.y0, std.fmt.bufPrint(&b, " THROW AWAY {s}? ", .{nm}) catch " THROW AWAY? ", theme.text_bright, theme.header_bg);
            buttons(c, r, r.y0 + 3, &.{ "YES", "NO" }, self.sel);
            hint(c, r, " LT/RT  ENTER  ESC = NO ");
            return;
        }
        c.putStr(r.x0 + 3, r.y0, " DUET ENDED WITH UNSAVED WORK ", theme.text_bright, theme.header_bg);
        const now = std.time.timestamp();
        const top = self.at -| (ROWS - 1);
        for (self.found[top..][0..self.rows()], 0..) |*f, i| {
            const on = top + i == self.at and self.n > 1;
            const y = r.y0 + 2 + i;
            const bg = if (on) theme.focus_bg else theme.bg;
            if (on) c.putRepeat(x - 1, y, r.w - 6, ' ', theme.bg, bg);
            question.text(c, x, y, question.fit(&nb, nameOf(f), NAME_W), if (on) theme.bg else theme.accent_hot, bg);
            const ago = age(&b, now - f.origin.time);
            c.putStr(r.x0 + r.w - 4 - ago.len, y, ago, if (on) theme.bg else theme.text, bg);
        }
        if (self.n > ROWS) c.putStr(r.x0 + 3, r.y0 + r.h - 1, std.fmt.bufPrint(&b, " {d} of {d} ", .{ self.at + 1, self.n }) catch "", theme.text_dim, theme.header_bg);
        const y = r.y0 + 3 + self.rows();
        const saved = self.here().origin.path() != null;
        c.putStr(x, y, if (saved) "It opens as unsaved changes. Your file is as you saved" else "It opens as unsaved changes. It has no file yet:", theme.text_dim, theme.bg);
        c.putStr(x, y + 1, if (saved) "it, until you press ^S." else "^S asks for a name.", theme.text_dim, theme.bg);
        buttons(c, r, y + 3, &.{ "OPEN THE COPY", "NOT NOW", "THROW AWAY" }, self.sel);
        hint(c, r, if (self.n > 1) " UP/DN  LT/RT  ENTER  ESC = NOT NOW " else " LT/RT  ENTER  ESC = NOT NOW ");
    }

    fn buttons(c: *TextCanvas, r: question.Question.Rect, y: usize, labels: []const []const u8, sel: usize) void {
        var total: usize = 3 * (labels.len - 1);
        for (labels) |l| total += l.len + 4;
        var x = r.x0 + (r.w - total) / 2;
        for (labels, 0..) |l, i| {
            const bg = if (sel == i) theme.focus_bg else theme.bg;
            const fg = if (sel == i) theme.bg else theme.text;
            c.putRepeat(x, y, l.len + 4, ' ', fg, bg);
            c.putStr(x + 2, y, l, fg, bg);
            x += l.len + 7;
        }
    }

    fn hint(c: *TextCanvas, r: question.Question.Rect, s: []const u8) void {
        c.putStr(r.x0 + r.w - s.len - 3, r.y0 + r.h - 1, s, theme.text_dim, theme.header_bg);
    }
};

fn age(buf: *[256]u8, secs: i64) []const u8 {
    const s: u64 = @intCast(@max(0, secs));
    if (s < 60) return "just now";
    const n, const unit = if (s < 3600) .{ s / 60, "minute" } else if (s < 86400) .{ s / 3600, "hour" } else .{ s / 86400, "day" };
    return std.fmt.bufPrint(buf, "{d} {s}{s} ago", .{ n, unit, @as([]const u8, if (n == 1) "" else "s") }) catch "";
}

// ---------------------------------------------------------------- tests

const t = std.testing;

/// An offer over nothing on disk: `take` and `deinit` are rescue.zig's tests.
fn ask(buf: []rescue.Found, names: []const ?[]const u8) Offer {
    for (buf[0..names.len], names, 0..) |*f, name, i| f.* = .{
        .arena = std.heap.ArenaAllocator.init(t.allocator),
        .folder = undefined,
        .origin = .{ .module_path = name, .quality_was = .fast, .time = std.time.timestamp() - @as(i64, @intCast(i)) * 4000 },
    };
    return Offer.init(t.allocator, buf[0..names.len]).?;
}

/// One key alone, and the frames after it.
fn press(o: *Offer, k: widgets.FormKey, frame: u64) ?Act {
    return o.key(k, frame) orelse o.tick(frame) orelse o.tick(frame + 1) orelse o.tick(frame + 2) orelse o.tick(frame + 3);
}

test "XXXIV.2g: ENTER opens, ESC is NOT NOW, THROW AWAY asks once more and stands on NO" {
    var buf: [3]rescue.Found = undefined;
    var o = ask(&buf, &.{ "/a.it", "/b.it", null });
    try t.expectEqual(.open, press(&o, .enter, 200).?);
    try t.expectEqual(.later, press(&o, .esc, 210).?);
    _ = o.key(.right, 220);
    try t.expectEqual(.later, press(&o, .enter, 230).?);
    // the cursor stops at both ends of the list
    for (0..5) |_| try t.expectEqual(null, press(&o, .down, 240));
    try t.expectEqual(2, o.at);
    for (0..5) |_| try t.expectEqual(null, press(&o, .right, 250));
    try t.expectEqual(null, press(&o, .enter, 260));
    try t.expect(o.sure);
    try t.expectEqual(null, press(&o, .up, 265)); // it is about that one
    try t.expectEqual(2, o.at);
    try t.expectEqual(null, press(&o, .enter, 270)); // NO
    try t.expect(!o.sure and o.sel == 0);
    for (0..2) |_| _ = o.key(.right, 280);
    try t.expectEqual(null, press(&o, .enter, 290));
    try t.expectEqual(null, press(&o, .esc, 300)); // NO as well, and still there
    try t.expect(!o.sure);
    for (0..2) |_| _ = o.key(.right, 310);
    try t.expectEqual(null, press(&o, .enter, 320));
    _ = o.key(.left, 330);
    try t.expectEqual(.away, press(&o, .enter, 340).?);
    try t.expect(!o.sure and o.sel == 0);
}

test "XXXIV.2g: a paste answers nothing, and an ENTER means the row it was pressed on" {
    var buf: [2]rescue.Found = undefined;
    var o = ask(&buf, &.{ "/a.it", "/b.it" });
    for (0..3) |sel| for ([_][]const u8{ "yes\ry", "y\r", "\r\r", "\ry" }) |paste| for ([_]u64{ 0, 2, 1 }) |per| {
        o.sel = sel;
        o.typed_at = null; // the first keys there are
        var f: u64 = 200;
        for (paste, 0..) |c, i| {
            f = 200 + if (per == 0) 0 else i / per;
            try t.expectEqual(null, o.key(if (c == '\r') .enter else .{ .char = c }, f));
            if (i + 1 < paste.len) try t.expectEqual(null, o.tick(f));
        }
        for (f..f + 5) |g| try t.expectEqual(null, o.tick(g));
        try t.expect(!o.sure);
    };
    o.sel = 0;
    try t.expectEqual(null, o.key(.enter, 300));
    try t.expectEqual(null, o.key(.down, 301));
    try t.expectEqual(.open, o.tick(302).?);
    try t.expectEqual(0, o.at);
    // ^C's question came up behind it, and was answered NO much later
    try t.expectEqual(null, o.key(.enter, 400));
    try t.expectEqual(null, o.tick(500));
    try t.expectEqual(null, o.tick(501));
}

test "XXXIV.2g: the words, and it fits 80x24 with a long list and long names" {
    var c = try TextCanvas.init(t.allocator, 80, 24);
    defer c.deinit();
    const long = "/x/" ++ "m\u{fc}ller " ** 30 ++ "end.swm";
    const names = [_]?[]const u8{ "/s/60minuteman.swm", null, long, "/\xff\xfe.it", "/e.it", "/f.it", "/g.it", "/h.it", "/i.it", "/j.it", "/last.it" };
    var buf: [names.len]rescue.Found = undefined;
    for ([_]usize{ 1, 2, 8, names.len }) |n| for ([_]bool{ false, true }) |sure| for (0..n) |at| {
        var o = ask(&buf, names[0..n]);
        o.at = at;
        o.sure = sure;
        c.clear();
        o.draw(&c);
        const r = o.rect(80, 24);
        try t.expect(r.x0 > 0 and r.x0 + r.w < 80 and r.y0 > 0 and r.y0 + r.h < 24);
        for (c.cells, 0..) |cl, i| {
            const x = i % 80;
            const y = i / 80;
            if (x < r.x0 or x >= r.x0 + r.w or y < r.y0 or y >= r.y0 + r.h) try t.expectEqual(0, cl.ch);
        }
        for (r.y0 + 1..r.y0 + r.h - 1) |y| {
            try t.expectEqual('│', c.cells[y * 80 + r.x0].ch);
            try t.expectEqual('│', c.cells[y * 80 + r.x0 + r.w - 1].ch);
        }
        // the row it is about is on screen
        const shown = try c.dumpAlloc(t.allocator);
        defer t.allocator.free(shown);
        const says = [_][]const u8{ "60minuteman.swm", "a new song, never saved", "...", "a file", "e.it", "f.it", "g.it", "h.it", "i.it", "j.it", "last.it" };
        try t.expect(std.mem.indexOf(u8, shown, says[at]) != null);
        const words: []const []const u8 = if (sure)
            &.{ " THROW AWAY ", "YES", "NO", " LT/RT  ENTER  ESC = NO " }
        else
            &.{ " DUET ENDED WITH UNSAVED WORK ", "OPEN THE COPY", "NOT NOW", "THROW AWAY", " ESC = NOT NOW " };
        for (words) |want| try t.expect(std.mem.indexOf(u8, shown, want) != null);
        // a song that was never saved has no file to be as it was
        try t.expectEqual(!sure and names[at] != null, std.mem.indexOf(u8, shown, "Your file is as you saved") != null);
        try t.expectEqual(!sure and names[at] == null, std.mem.indexOf(u8, shown, "^S asks for a name.") != null);
        try t.expectEqual(n > ROWS and !sure, std.mem.indexOf(u8, shown, " of 11 ") != null);
    };
    var b: [256]u8 = undefined;
    for ([_]i64{ -50, 59, 60, 7199, 7200, 90000, 200000 }, [_][]const u8{ "just now", "just now", "1 minute ago", "1 hour ago", "2 hours ago", "1 day ago", "2 days ago" }) |s, want|
        try t.expectEqualStrings(want, age(&b, s));
}
