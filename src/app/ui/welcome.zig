//! THE WELCOME: what somebody needs in the first five minutes, over the PROJECT
//! page, once. A start without a song shows it when the logo has gone;
//! config.zon remembers that. CTRL+P on the PROJECT page has it again.
//!
//! Every key it names comes out of the layout in use, and one that this layout
//! does not have is left out with its words. When it stands, and what its two
//! buttons do, is main.zig's.

const std = @import("std");
const builtin = @import("builtin");
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const kb = @import("keymap.zig");
const Rect = @import("question.zig").Question.Rect;
const TextCanvas = @import("canvas.zig").TextCanvas;

/// What a button does. `.empty` closes it over the empty song, and so does ESC.
pub const Act = enum { songs, empty };

/// A key and what it is good for: an action's own key, or one that is always the same.
const Item = struct {
    key: union(enum) { act: kb.Action, fixed: []const u8 },
    /// `{}` in it is the key once more
    text: []const u8,
    /// a sentence stands off its key a little
    off: u8 = 1,

    fn name(self: *const Item, km: *const kb.Keymap, buf: *[kb.LABEL_MAX + 4]u8) []const u8 {
        return switch (self.key) {
            .act => |a| keyOf(km, a, buf),
            .fixed => |s| s,
        };
    }

    /// The cells it takes, 0 without a key.
    fn width(self: *const Item, km: *const kb.Keymap) usize {
        var buf: [kb.LABEL_MAX + 4]u8 = undefined;
        const n = self.name(km, &buf).len;
        if (n == 0) return 0;
        const again = std.mem.indexOf(u8, self.text, "{}") != null;
        return n + self.off + self.text.len + if (again) n - 2 else 0;
    }
};

fn act(a: kb.Action, text: []const u8) Item {
    return .{ .key = .{ .act = a }, .text = text };
}
fn fix(key: []const u8, text: []const u8) Item {
    return .{ .key = .{ .fixed = key }, .text = text };
}

const LINES = [_]struct { head: []const u8, items: []const Item }{
    .{ .head = "HEAR IT", .items = &.{ act(.open_file, "open a song"), act(.play_start, "play"), act(.stop, "stop") } },
    .{ .head = "LOOK", .items = &.{
        act(.page_pattern, "PATTERN"),
        act(.page_samples, "SAMPLES"),
        act(.page_rack, "INSTRUMENTS"),
        act(.page_project, "PROJECT"),
    } },
    .{ .head = "CHANGE IT", .items = &.{ fix("ARROWS", "walk"), fix("SHIFT+ARROWS", "change a value") } },
    .{ .head = "PLAY IT", .items = &.{.{ .key = .{ .act = .jam_toggle }, .text = "the keys are a piano, {} again: they type", .off = 2 }} },
    .{ .head = "LOST?", .items = &.{ act(.pattern_ops, "all you can do here"), act(.help, "all the keys"), act(.undo, "undo") } },
};
const MAC = "F keys: hold FN if they change light or sound";
const BUTTONS = [_][]const u8{ "OPEN A SONG", "START EMPTY" };

const W = 76;
const TEXT_X = 14; // where the lines begin, inside the box
const TITLE = " WELCOME TO DUET ";
const ASIDE = " played with the keyboard ";

/// The key as a stranger reads it: the first of the action's keys, but CTRL and a
/// letter before the letter alone, which is a piano key or a digit on half the pages.
fn keyOf(km: *const kb.Keymap, a: kb.Action, buf: *[kb.LABEL_MAX + 4]u8) []const u8 {
    var key = km.label(a);
    if (key.len == 1 and std.ascii.isAlphabetic(key[0])) {
        var all = std.mem.tokenizeScalar(u8, km.labelAll(a), ' ');
        while (all.next()) |k| if (k.len == 2 and k[0] == '^') {
            key = k;
            break;
        };
    }
    if (key.len < 2 or key[0] != '^') return key;
    return std.fmt.bufPrint(buf, "CTRL+{s}", .{key[1..]}) catch key;
}

pub const Welcome = struct {
    sel: usize = 0,
    mac: bool = builtin.os.tag == .macos,

    /// ENTER and ESC answer; the arrows and TAB go from button to button. Null =
    /// it stays. (A key that means something elsewhere is the loop's: it closes
    /// the welcome and does what it does.)
    pub fn key(self: *Welcome, k: widgets.FormKey) ?Act {
        switch (k) {
            .left, .up => self.sel = 0,
            .right, .down => self.sel = BUTTONS.len - 1,
            .esc => return .empty,
            .enter => return @enumFromInt(self.sel),
            else => {},
        }
        return null;
    }

    pub fn tab(self: *Welcome) void {
        self.sel = (self.sel + 1) % BUTTONS.len;
    }

    pub fn rect(self: *const Welcome, cw: usize, ch: usize) Rect {
        const h: usize = LINES.len + 8 + @as(usize, @intFromBool(self.mac));
        return .{ .x0 = (cw -| W) / 2, .y0 = (ch -| h) / 2, .w = W, .h = h };
    }

    pub fn draw(self: *const Welcome, c: *TextCanvas, km: *const kb.Keymap) void {
        const r = self.rect(c.w, c.h);
        widgets.frame(c, r.x0, r.y0, r.w, r.h, "");
        c.putStr(r.x0 + 3, r.y0, TITLE, theme.text_bright, theme.header_bg);
        c.putStr(r.x0 + r.w - ASIDE.len - 3, r.y0, ASIDE, theme.text_dim, theme.header_bg);
        const end = r.x0 + r.w - 2;
        var y = r.y0 + 2;
        for (LINES) |line| {
            var whole: usize = 0;
            for (line.items) |*it| whole += it.width(km);
            if (whole == 0) continue; // this layout has no key for any of it
            c.putStr(r.x0 + 3, y, line.head, theme.chan_hdr, theme.bg);
            // wide between two items where the line has the room
            const gap: usize = if (TEXT_X + whole + 5 * (line.items.len - 1) + 4 <= W) 5 else 3;
            var x = r.x0 + TEXT_X;
            for (line.items) |*it| {
                const w = it.width(km);
                if (w == 0 or x + w > end) continue;
                var kbuf: [kb.LABEL_MAX + 4]u8 = undefined;
                const name = it.name(km, &kbuf);
                c.putStr(x, y, name, theme.accent_hot, theme.bg);
                const tx = x + name.len + it.off;
                if (std.mem.indexOf(u8, it.text, "{}")) |at| {
                    c.putStr(tx, y, it.text[0..at], theme.text, theme.bg);
                    c.putStr(tx + at, y, name, theme.accent_hot, theme.bg);
                    c.putStr(tx + at + name.len, y, it.text[at + 2 ..], theme.text, theme.bg);
                } else c.putStr(tx, y, it.text, theme.text, theme.bg);
                x += w + gap;
            }
            y += 1;
        }
        if (self.mac) {
            c.putStr(r.x0 + TEXT_X, y, MAC, theme.text_dim, theme.bg);
            y += 1;
        }
        y += 1;
        c.putStr(r.x0 + 3, y, "ENTER", theme.accent_hot, theme.bg);
        c.putStr(r.x0 + 9, y, "presses a", theme.text, theme.bg);
        widgets.button(c, r.x0 + 19, y, "BUTTON", false);
        c.putStr(r.x0 + 34, y, "ESC", theme.accent_hot, theme.bg);
        c.putStr(r.x0 + 38, y, "closes", theme.text, theme.bg);
        y += 2;
        var total: usize = 4 * (BUTTONS.len - 1);
        for (BUTTONS) |b| total += b.len + 4;
        var x = r.x0 + (r.w - total) / 2;
        for (BUTTONS, 0..) |b, i| {
            widgets.button(c, x, y, b, self.sel == i);
            x += b.len + 8;
        }
    }
};

// ---------------------------------------------------------------- tests

const t = std.testing;

fn shown(km: *const kb.Keymap, mac: bool, w: usize, h: usize) ![]const u8 {
    var c = try TextCanvas.init(t.allocator, w, h);
    defer c.deinit();
    const wel = Welcome{ .mac = mac };
    wel.draw(&c, km);
    return c.dumpAlloc(t.allocator);
}

fn expectLines(text: []const u8, want: []const []const u8) !void {
    for (want) |l| if (std.mem.indexOf(u8, text, l) == null) {
        std.debug.print("no \"{s}\" in\n{s}\n", .{ l, text });
        return error.NoLine;
    };
}

test "the welcome says the keys of the layout in use, and leaves out what it has none for" {
    const imp = kb.default();
    const a = try shown(&imp, true, 80, 24);
    defer t.allocator.free(a);
    try expectLines(a, &.{
        "WELCOME TO DUET",                                         "played with the keyboard",
        "HEAR IT    CTRL+O open a song     F5 play     F8 stop",   "LOOK       F2 PATTERN   F3 SAMPLES   F4 INSTRUMENTS   F12 PROJECT",
        "CHANGE IT  ARROWS walk     SHIFT+ARROWS change a value",  "PLAY IT    SPACE  the keys are a piano, SPACE again: they type",
        "LOST?      CTRL+P all you can do here   ? all the keys   CTRL+Z undo", MAC,
        "OPEN A SONG",                                             "START EMPTY",
        "ESC closes",
    });
    const sw = try kb.builtin(t.allocator, .sidwizard);
    const b = try shown(&sw, false, 80, 24);
    defer t.allocator.free(b);
    try expectLines(b, &.{ "CTRL+O open a song     F1 play     F4 stop", "LOOK       F5 PATTERN     F7 INSTRUMENTS     F8 PROJECT" });
    try t.expect(std.mem.indexOf(u8, b, "SAMPLES") == null);
    try t.expect(std.mem.indexOf(u8, b, MAC) == null);

    // a layout of somebody's own, with a line's only key gone and long names: what has no room
    // is left out, whole
    const own = try kb.loadSlice(t.allocator,
        \\.{ .jam_toggle = "none", .open_file = "alt+shift+o", .play_start = "alt+shift+p", .stop = "alt+shift+q" }
    );
    const o = try shown(&own, false, 80, 24);
    defer t.allocator.free(o);
    try expectLines(o, &.{"HEAR IT    ALT+SHIFT+O open a song   ALT+SHIFT+P play  "});
    for ([_][]const u8{ "piano", "PLAY IT", "ALT+SHIFT+Q" }) |no| try t.expect(std.mem.indexOf(u8, o, no) == null);
}

test "the welcome fits every window, and nothing is written over its frame" {
    const km = kb.default();
    for ([_][2]usize{ .{ 80, 24 }, .{ 81, 25 }, .{ 140, 40 }, .{ 300, 90 } }) |sz| for ([_]bool{ false, true }) |mac| {
        var c = try TextCanvas.init(t.allocator, sz[0], sz[1]);
        defer c.deinit();
        const wel = Welcome{ .mac = mac };
        const r = wel.rect(sz[0], sz[1]);
        try t.expect(r.x0 + r.w <= sz[0] and r.y0 + r.h <= sz[1]);
        wel.draw(&c, &km);
        for (r.y0 + 1..r.y0 + r.h - 1) |y| {
            try t.expectEqual(@as(u21, 0x2502), c.cells[y * c.w + r.x0].ch); // │
            try t.expectEqual(@as(u21, 0x2502), c.cells[y * c.w + r.x0 + r.w - 1].ch);
        }
    };
}

test "the welcome opens on OPEN A SONG, and ESC is START EMPTY" {
    var w = Welcome{};
    try t.expectEqual(Act.songs, w.key(.enter).?);
    try t.expectEqual(Act.empty, w.key(.esc).?);
    try t.expectEqual(@as(?Act, null), w.key(.right));
    try t.expectEqual(Act.empty, w.key(.enter).?);
    _ = w.key(.left);
    w.tab();
    try t.expectEqual(Act.empty, w.key(.enter).?);
    w.tab();
    try t.expectEqual(Act.songs, w.key(.enter).?);
    try t.expectEqual(@as(?Act, null), w.key(.{ .char = 'y' }));
}
